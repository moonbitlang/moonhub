///|
const MAX_TRACKED_ROUTES : Int32 = 256

///|
const ROUTE_SAMPLE_CAPACITY : Int32 = 256

///|
const GLOBAL_SAMPLE_CAPACITY : Int32 = 1024

///|
const HOURLY_BUCKET_COUNT : Int32 = 24

///|
const HOURLY_SAMPLE_CAPACITY : Int32 = 128

///|
const RECENT_SLOW_CAPACITY : Int32 = 50

///|
const DEFAULT_SLOW_THRESHOLD_MS : Int64 = 250L

///|
const HOUR_MS : Int64 = 3_600_000L

///|
const OVERFLOW_ROUTE : String = "<other>"

///|
priv struct SampleStats {
  mut count : Int64
  mut status_2xx : Int64
  mut status_3xx : Int64
  mut status_4xx : Int64
  mut status_5xx : Int64
  mut sum_ms : Int64
  mut max_ms : Int64
  samples : Array[Int64]
  capacity : Int32
  mut next : Int32
}

///|
fn SampleStats::new(capacity : Int32) -> SampleStats {
  {
    count: 0L,
    status_2xx: 0L,
    status_3xx: 0L,
    status_4xx: 0L,
    status_5xx: 0L,
    sum_ms: 0L,
    max_ms: 0L,
    samples: [],
    capacity,
    next: 0,
  }
}

///|
fn SampleStats::clear(self : SampleStats) -> Unit {
  self.count = 0L
  self.status_2xx = 0L
  self.status_3xx = 0L
  self.status_4xx = 0L
  self.status_5xx = 0L
  self.sum_ms = 0L
  self.max_ms = 0L
  self.samples.clear()
  self.next = 0
}

///|
fn SampleStats::record(
  self : SampleStats,
  status : Int32,
  duration_ms : Int64,
) -> Unit {
  self.count += 1L
  if status >= 200 && status < 300 {
    self.status_2xx += 1L
  } else if status >= 300 && status < 400 {
    self.status_3xx += 1L
  } else if status >= 400 && status < 500 {
    self.status_4xx += 1L
  } else if status >= 500 {
    self.status_5xx += 1L
  }
  self.sum_ms += duration_ms
  if duration_ms > self.max_ms {
    self.max_ms = duration_ms
  }
  if self.capacity > 0 {
    if self.samples.length() < self.capacity {
      self.samples.push(duration_ms)
    } else {
      self.samples[self.next] = duration_ms
      self.next = (self.next + 1) % self.capacity
    }
  }
}

///|
fn percentile_sorted(sorted : Array[Int64], pct : Int32) -> Int64 {
  let n = sorted.length()
  if n == 0 {
    return 0L
  }
  let rank = (pct * n + 99) / 100
  let idx = if rank <= 1 { 0 } else if rank >= n { n - 1 } else { rank - 1 }
  sorted[idx]
}

///|
fn SampleStats::percentiles(self : SampleStats) -> (Int64, Int64, Int64) {
  let sorted = self.samples.copy()
  sorted.sort()
  (
    percentile_sorted(sorted, 50),
    percentile_sorted(sorted, 95),
    percentile_sorted(sorted, 99),
  )
}

///|
#derive(ToJson(fields(method_name(rename="method"))))
pub(all) struct RouteMetricsSnapshot {
  method_name : String
  route : String
  count : Int64
  status_2xx : Int64
  status_3xx : Int64
  status_4xx : Int64
  status_5xx : Int64
  p50_ms : Int64
  p95_ms : Int64
  p99_ms : Int64
  max_ms : Int64
  mean_ms : Int64
}

///|
#derive(ToJson)
pub(all) struct HourlyBucketSnapshot {
  bucket_start_ms : Int64
  count : Int64
  status_5xx : Int64
  p50_ms : Int64
  p95_ms : Int64
  p99_ms : Int64
  max_ms : Int64
}

///|
#derive(ToJson(fields(method_name(rename="method"))))
pub(all) struct SlowRequestRecord {
  timestamp_ms : Int64
  method_name : String
  route : String
  status : Int32
  duration_ms : Int64
}

///|
#derive(ToJson)
pub(all) struct HttpMetricsSnapshot {
  started_at_ms : Int64
  captured_at_ms : Int64
  uptime_ms : Int64
  slow_threshold_ms : Int64
  total_requests : Int64
  status_2xx : Int64
  status_3xx : Int64
  status_4xx : Int64
  status_5xx : Int64
  p50_ms : Int64
  p95_ms : Int64
  p99_ms : Int64
  max_ms : Int64
  tracked_routes : Int32
  routes : Array[RouteMetricsSnapshot]
  hourly_buckets : Array[HourlyBucketSnapshot]
  recent_slow : Array[SlowRequestRecord]
}

///|
/// Bounded in-process HTTP latency and status observability store.
struct HttpMetrics {
  slow_threshold_ms : Int64
  now_wall_ms : () -> Int64
  now_mono_ms : () -> Int64
  mut started_at_ms : Int64
  global : SampleStats
  routes : Map[String, (String, String, SampleStats)]
  hourly_buckets : Array[(Int64, SampleStats)]
  recent_slow : Array[SlowRequestRecord]
}

///|
pub fn HttpMetrics::new(
  slow_threshold_ms~ : Int64 = DEFAULT_SLOW_THRESHOLD_MS,
  now_wall_ms~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
  now_mono_ms~ : () -> Int64 = () => @async.now(),
) -> HttpMetrics {
  {
    slow_threshold_ms,
    now_wall_ms,
    now_mono_ms,
    started_at_ms: now_wall_ms(),
    global: SampleStats::new(GLOBAL_SAMPLE_CAPACITY),
    routes: {},
    hourly_buckets: [],
    recent_slow: [],
  }
}

///|
pub fn HttpMetrics::reset(self : HttpMetrics) -> Unit {
  self.started_at_ms = (self.now_wall_ms)()
  self.global.clear()
  self.routes.clear()
  self.hourly_buckets.clear()
  self.recent_slow.clear()
}

///|
fn HttpMetrics::record_hourly(
  self : HttpMetrics,
  timestamp_ms : Int64,
  status : Int32,
  duration_ms : Int64,
) -> Unit {
  let bucket_start = if timestamp_ms <= 0L {
    0L
  } else {
    timestamp_ms / HOUR_MS * HOUR_MS
  }
  for pair in self.hourly_buckets {
    if pair.0 == bucket_start {
      pair.1.record(status, duration_ms)
      return
    }
  }
  let stats = SampleStats::new(HOURLY_SAMPLE_CAPACITY)
  stats.record(status, duration_ms)
  self.hourly_buckets.push((bucket_start, stats))
  while self.hourly_buckets.length() > HOURLY_BUCKET_COUNT {
    ignore(self.hourly_buckets.remove(0))
  }
}

///|
pub fn HttpMetrics::record(
  self : HttpMetrics,
  method_name : String,
  route : String,
  status : Int32,
  duration_ms : Int64,
) -> Unit {
  let clamped = if duration_ms < 0L { 0L } else { duration_ms }
  let now_wall = (self.now_wall_ms)()
  self.global.record(status, clamped)
  self.record_hourly(now_wall, status, clamped)

  let raw_key = "\{method_name} \{route}"
  let (effective_route, key) = if self.routes.contains(raw_key) ||
    self.routes.length() < MAX_TRACKED_ROUTES {
    (route, raw_key)
  } else {
    (OVERFLOW_ROUTE, "\{method_name} \{OVERFLOW_ROUTE}")
  }
  let stats = match self.routes.get(key) {
    Some((_, _, existing)) => existing
    None => {
      let created = SampleStats::new(ROUTE_SAMPLE_CAPACITY)
      self.routes[key] = (method_name, effective_route, created)
      created
    }
  }
  stats.record(status, clamped)

  if clamped >= self.slow_threshold_ms {
    if self.recent_slow.length() >= RECENT_SLOW_CAPACITY {
      ignore(self.recent_slow.remove(0))
    }
    self.recent_slow.push({
      timestamp_ms: now_wall,
      method_name,
      route: effective_route,
      status,
      duration_ms: clamped,
    })
  }
}

///|
pub fn HttpMetrics::snapshot(
  self : HttpMetrics,
  sort_by~ : String = "p95",
) -> HttpMetricsSnapshot {
  let captured_at_ms = (self.now_wall_ms)()
  let uptime_ms = if captured_at_ms > self.started_at_ms {
    captured_at_ms - self.started_at_ms
  } else {
    0L
  }
  let (p50_ms, p95_ms, p99_ms) = self.global.percentiles()
  let routes : Array[RouteMetricsSnapshot] = []
  for _, entry in self.routes {
    let (method_name, route, stats) = entry
    let (rp50, rp95, rp99) = stats.percentiles()
    routes.push({
      method_name,
      route,
      count: stats.count,
      status_2xx: stats.status_2xx,
      status_3xx: stats.status_3xx,
      status_4xx: stats.status_4xx,
      status_5xx: stats.status_5xx,
      p50_ms: rp50,
      p95_ms: rp95,
      p99_ms: rp99,
      max_ms: stats.max_ms,
      mean_ms: if stats.count > 0L {
        stats.sum_ms / stats.count
      } else {
        0L
      },
    })
  }
  routes.sort_by((a, b) => {
    let primary = match sort_by {
      "p99" => b.p99_ms.compare(a.p99_ms)
      "max" => b.max_ms.compare(a.max_ms)
      "count" => b.count.compare(a.count)
      "errors" => {
        let e5 = b.status_5xx.compare(a.status_5xx)
        if e5 != 0 {
          e5
        } else {
          b.status_4xx.compare(a.status_4xx)
        }
      }
      _ => b.p95_ms.compare(a.p95_ms)
    }
    if primary != 0 {
      primary
    } else if b.count != a.count {
      b.count.compare(a.count)
    } else if a.route != b.route {
      a.route.compare(b.route)
    } else {
      a.method_name.compare(b.method_name)
    }
  })

  let hourly_buckets = self.hourly_buckets.map(pair => {
    let (bp50, bp95, bp99) = pair.1.percentiles()
    {
      bucket_start_ms: pair.0,
      count: pair.1.count,
      status_5xx: pair.1.status_5xx,
      p50_ms: bp50,
      p95_ms: bp95,
      p99_ms: bp99,
      max_ms: pair.1.max_ms,
    }
  })
  hourly_buckets.sort_by((a, b) => b.bucket_start_ms.compare(a.bucket_start_ms))

  let recent_slow : Array[SlowRequestRecord] = []
  for i = self.recent_slow.length() - 1; i >= 0; i = i - 1 {
    recent_slow.push(self.recent_slow[i])
  }

  {
    started_at_ms: self.started_at_ms,
    captured_at_ms,
    uptime_ms,
    slow_threshold_ms: self.slow_threshold_ms,
    total_requests: self.global.count,
    status_2xx: self.global.status_2xx,
    status_3xx: self.global.status_3xx,
    status_4xx: self.global.status_4xx,
    status_5xx: self.global.status_5xx,
    p50_ms,
    p95_ms,
    p99_ms,
    max_ms: self.global.max_ms,
    tracked_routes: self.routes.length(),
    routes,
    hourly_buckets,
    recent_slow,
  }
}

///|
fn normalize_tail_segment(segment : String) -> String {
  if !segment.is_empty() && segment.iter().all(c => c.is_ascii_digit()) {
    ":id"
  } else if segment.length() >= 7 &&
    segment
    .iter()
    .all(c => {
      c.is_ascii_digit() || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
    }) {
    ":sha"
  } else {
    segment
  }
}

///|
fn join_tail(prefix : String, rest : ArrayView[String]) -> String {
  if rest.is_empty() {
    return prefix
  }
  let out = StringBuilder()
  out.write_string(prefix)
  for part in rest {
    out.write_char('/')
    out.write_string(normalize_tail_segment(part))
  }
  out.to_string()
}

///|
/// Normalize a concrete HTTP request path into a low-cardinality route template.
/// Never retains owner names, repository names, numeric IDs, commit SHAs or paths.
pub fn normalize_route_template(path : StringView) -> String {
  let segments : Array[String] = []
  for part in path.split("/") {
    let s = part.to_owned()
    if !s.is_empty() {
      segments.push(s)
    }
  }
  match segments[:] {
    [] => "/"
    [first, ..] if first == @domain.PUBLIC_ASSETS_OWNER =>
      "/\{@domain.PUBLIC_ASSETS_OWNER}/*"
    ["-", "api", "v1", "repos"] => "/-/api/v1/repos"
    ["-", "api", "v1", "repos", _] => "/-/api/v1/repos/:owner"
    ["-", "api", "v1", "repos", _, _] => "/-/api/v1/repos/:owner/:repo"
    ["-", "api", "v1", "repos", _, _, res, .. rest] =>
      match res {
        "issues"
        | "mrs"
        | "pulls"
        | "runs"
        | "jobs"
        | "releases"
        | "webhooks"
        | "deploy-keys"
        | "mirrors"
        | "environments"
        | "secrets"
        | "variables"
        | "branches"
        | "commits"
        | "attachments" =>
          match rest {
            [] => "/-/api/v1/repos/:owner/:repo/\{res}"
            [_, .. more] =>
              join_tail("/-/api/v1/repos/:owner/:repo/\{res}/:id", more)
          }
        _ => "/-/api/v1/repos/:owner/:repo/*"
      }
    ["-", "api", "v1", scope, .. rest] =>
      match scope {
        "user" | "inbox" | "teams" | "ssh-keys" | "tokens" | "auth" =>
          join_tail("/-/api/v1/\{scope}", rest)
        _ => "/-/api/v1/*"
      }
    ["-", "runner-api", "v1", action, ..] =>
      "/-/runner-api/v1/\{normalize_tail_segment(action)}"
    ["-", "artifact-blobs", ..] => "/-/artifact-blobs/*"
    ["-", "mcp", ..] => "/-/mcp"
    ["-", "admin", "settings", page, .. rest] =>
      match page {
        "ssh"
        | "mail"
        | "users"
        | "registration-codes"
        | "metrics"
        | "metrics.json" => join_tail("/-/admin/settings/\{page}", rest)
        _ => "/-/admin/*"
      }
    ["-", "admin", "pipelines", "providers", .. rest] =>
      join_tail("/-/admin/pipelines/providers", rest)
    ["-", "settings", page, .. rest] =>
      match page {
        "profile" | "ssh-keys" | "tokens" =>
          join_tail("/-/settings/\{page}", rest)
        _ => "/-/settings/*"
      }
    ["-", "orgs"] => "/-/orgs"
    ["-", "orgs", "new"] => "/-/orgs/new"
    ["-", "teams"] => "/-/teams"
    ["-", "teams", "new"] => "/-/teams/new"
    ["-", page] if page == "notifications" ||
      page == "login" ||
      page == "logout" ||
      page == "register" ||
      page == "change-password" ||
      page == "password-reset" => "/-/\{page}"
    ["-", page, ..] => "/-/\{page}/*"
    ["api", "graphql", ..] => "/api/graphql"
    ["api", "v3", "repos", _, _] => "/api/v3/repos/:owner/:repo"
    ["api", "v3", "repos", _, _, res, ..] =>
      "/api/v3/repos/:owner/:repo/\{normalize_tail_segment(res)}"
    ["api", ..] => "/api/*"
    ["twirp", svc, meth, ..] => "/twirp/\{svc}/\{meth}"
    ["twirp", ..] => "/twirp/*"
    [_] => "/:owner"
    [_, "-", section, .. rest] =>
      match section {
        "repositories" | "teams" | "members" | "invitations" | "settings" =>
          join_tail("/:owner/-/\{section}", rest)
        _ => "/:owner/-/*"
      }
    [_, repo, .. rest] if repo.has_suffix(".git") =>
      match rest {
        [] => "/:owner/:repo.git"
        ["info", "refs", ..] => "/:owner/:repo.git/info/refs"
        ["git-upload-pack", ..] => "/:owner/:repo.git/git-upload-pack"
        ["git-receive-pack", ..] => "/:owner/:repo.git/git-receive-pack"
        _ => "/:owner/:repo.git/*"
      }
    [_, _] => "/:owner/:repo"
    [_, _, section, .. rest] =>
      match section {
        "blob" | "tree" | "raw" | "blame" | "compare" | "attachments" =>
          "/:owner/:repo/\{section}/*"
        "info" if rest is ["refs", ..] => "/:owner/:repo/info/refs"
        "git-upload-pack" => "/:owner/:repo/git-upload-pack"
        "git-receive-pack" => "/:owner/:repo/git-receive-pack"
        "commit" =>
          match rest {
            [_] => "/:owner/:repo/commit/:sha"
            [_, "diff"] => "/:owner/:repo/commit/:sha/diff"
            [_, "diff", "files"] => "/:owner/:repo/commit/:sha/diff/files"
            _ => "/:owner/:repo/commit/*"
          }
        "-" =>
          match rest {
            ["browse", "refs"] => "/:owner/:repo/-/browse/refs"
            ["browse", _, "count"] => "/:owner/:repo/-/browse/:sha/count"
            ["browse", _, "history"] => "/:owner/:repo/-/browse/:sha/history"
            ["browse", _, "files"] => "/:owner/:repo/-/browse/:sha/files"
            ["browse", ..] => "/:owner/:repo/-/browse/*"
            _ => "/:owner/:repo/-/*"
          }
        "commits" =>
          if rest.is_empty() {
            "/:owner/:repo/commits"
          } else {
            "/:owner/:repo/commits/*"
          }
        "merge-requests" | "issues" | "pipelines" | "releases" =>
          match rest {
            [] => "/:owner/:repo/\{section}"
            ["new"] => "/:owner/:repo/\{section}/new"
            [_] => "/:owner/:repo/\{section}/:id"
            [_, sub, ..] =>
              match sub {
                "files"
                | "commits"
                | "checks"
                | "comments"
                | "reviews"
                | "merge"
                | "close"
                | "reopen"
                | "edit"
                | "jobs"
                | "logs"
                | "artifacts"
                | "cancel"
                | "rerun"
                | "assets" => "/:owner/:repo/\{section}/:id/\{sub}"
                _ => "/:owner/:repo/\{section}/:id/*"
              }
          }
        "settings" =>
          match rest {
            [] => "/:owner/:repo/settings"
            [tab, ..] =>
              match tab {
                "branches"
                | "deploy-keys"
                | "webhooks"
                | "mirrors"
                | "secrets"
                | "variables"
                | "environments"
                | "danger-zone" => "/:owner/:repo/settings/\{tab}"
                _ => "/:owner/:repo/settings/*"
              }
          }
        _ => "/:owner/:repo/*"
      }
  }
}

///|
pub fn http_method_name(meth : @http.RequestMethod) -> String {
  match meth {
    Get => "GET"
    Head => "HEAD"
    Post => "POST"
    Put => "PUT"
    Delete => "DELETE"
    Connect => "CONNECT"
    Options => "OPTIONS"
    Trace => "TRACE"
    Patch => "PATCH"
  }
}

///|
/// Root HTTP middleware that records per-route latency/status statistics and
/// emits a standard `Server-Timing: app;dur=<ms>` header on every response.
pub fn http_observability_middleware(
  metrics : HttpMetrics,
) -> @moonback.Middleware {
  Middleware(next => {
    (req, res) => {
      let started = (metrics.now_mono_ms)()
      let method_name = http_method_name(req.meth)
      let base_route = normalize_route_template(req.path)
      let route = if base_route == "/:owner/:repo/blob/*" &&
        req.query().get("download") == Some("1") {
        "/:owner/:repo/blob/*?download=1"
      } else {
        base_route
      }
      let recorded : Ref[Bool] = { val: false, }
      let wrapped = @moonback.Responder((status, headers) => {
        let elapsed = (metrics.now_mono_ms)() - started
        let duration_ms = if elapsed < 0L { 0L } else { elapsed }
        if !recorded.val {
          recorded.val = true
          metrics.record(method_name, route, status, duration_ms)
        }
        let updated = headers.to_mut()
        updated.add("Server-Timing", "app;dur=\{duration_ms}")
        res.respond(status~, headers=updated)
      })
      errdefer (if !recorded.val {
        recorded.val = true
        let elapsed = (metrics.now_mono_ms)() - started
        let duration_ms = if elapsed < 0L { 0L } else { elapsed }
        metrics.record(method_name, route, 500, duration_ms)
      })
      next(req, wrapped)
    }
  })
}

///|
extenum @moonback.TypedBox += {
  HttpMetricsDependency(HttpMetrics)
}

///|
pub let http_metrics_key : @moonback.TypedKey[HttpMetrics] = TypedKey(
  name="moonhub.http_metrics",
  box=value => HttpMetricsDependency(value),
  unbox=value => {
    match value {
      HttpMetricsDependency(metrics) => Some(metrics)
      _ => None
    }
  },
)
