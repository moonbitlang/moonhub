///|
const SITE_METRICS_PATH : String = "/-/admin/settings/metrics"

///|
const SITE_METRICS_JSON_PATH : String = "/-/admin/settings/metrics.json"

///|
const SITE_METRICS_RESET_PATH : String = "/-/admin/settings/metrics/reset"

///|
let site_metrics_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let metrics = ctx.require(@web_context.http_metrics_key)
  ctx.get(SITE_METRICS_PATH, async fn(req, res) {
    let actor = require_site_admin(req)
    let sort_by = normalized_metrics_sort(req.query().get("sort"))
    res.send_html(
      render_site_metrics(
        assets,
        actor,
        metrics.snapshot(sort_by~),
        sort_by,
        @web_context.request_form_token(req, SITE_METRICS_RESET_PATH),
        req.query().get("reset") == Some("1"),
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.get(SITE_METRICS_JSON_PATH, async fn(req, res) {
    ignore(require_site_admin(req))
    let sort_by = normalized_metrics_sort(req.query().get("sort"))
    res.send_json(
      ToJson::to_json(metrics.snapshot(sort_by~)),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post(SITE_METRICS_RESET_PATH, async fn(req, res) {
    ignore(require_site_admin(req))
    ignore(@web_context.protected_form(req, SITE_METRICS_RESET_PATH))
    metrics.reset()
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{SITE_METRICS_PATH}?reset=1",
      ),
    )
  })
})

///|
fn require_site_admin(req : @moonback.Request) -> @domain.CurrentUser raise {
  let actor = @web_context.require_current_user(req)
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  actor
}

///|
fn normalized_metrics_sort(raw : String?) -> String {
  match raw {
    Some("p99" | "max" | "count" | "errors" as key) => key
    _ => "p95"
  }
}

///|
fn format_utc_datetime(epoch_ms : Int64) -> String {
  let pad2 = (n : Int64) => if n < 10L { "0\{n}" } else { "\{n}" }
  let secs = if epoch_ms < 0L { 0L } else { epoch_ms / 1000L }
  let rem = secs % 86400L
  let z = secs / 86400L + 719468L
  let era = (if z >= 0L { z } else { z - 146096L }) / 146097L
  let doe = z - era * 146097L
  let yoe = (doe - doe / 1460L + doe / 36524L - doe / 146096L) / 365L
  let doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
  let mp = (5L * doy + 2L) / 153L
  let day = doy - (153L * mp + 2L) / 5L + 1L
  let month = mp + (if mp < 10L { 3L } else { -9L })
  let year = yoe + era * 400L + (if month <= 2L { 1L } else { 0L })
  "\{year}-\{pad2(month)}-\{pad2(day)} \{pad2(rem / 3600L)}:\{pad2(rem % 3600L / 60L)}:\{pad2(rem % 60L)}"
}

///|
fn format_uptime(uptime_ms : Int64) -> String {
  let secs = if uptime_ms < 0L { 0L } else { uptime_ms / 1000L }
  let (days, hours, mins, rem) = (
    secs / 86400L,
    secs % 86400L / 3600L,
    secs % 3600L / 60L,
    secs % 60L,
  )
  if days > 0L {
    "\{days}d \{hours}h \{mins}m"
  } else if hours > 0L {
    "\{hours}h \{mins}m \{rem}s"
  } else if mins > 0L {
    "\{mins}m \{rem}s"
  } else {
    "\{rem}s"
  }
}

///|
fn format_error_rate(errors : Int64, total : Int64) -> String {
  if total <= 0L {
    "0.0%"
  } else {
    let tenths = errors * 1000L / total
    "\{tenths / 10L}.\{tenths % 10L}%"
  }
}

///|
fn render_sort_link(
  current : String,
  key : String,
  label : String,
) -> @moonback.Html {
  Html(b => {
    if current == key {
      b <+ "<strong>\{label}</strong>"
    } else {
      b <+ "<a href=\"\{SITE_METRICS_PATH}?sort=\{key}\">\{label}</a>"
    }
  })
}

///|
fn render_site_metrics(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  snapshot : @web_context.HttpMetricsSnapshot,
  sort_by : String,
  csrf : String,
  was_reset : Bool,
) -> @moonback.Html {
  @web_ui.layout(
    "Performance",
    assets,
    Html(b => {
      b <+
        $|<div class="page-heading page-heading--actions"><div><h1>Performance</h1><p class="page-subtitle">In-process HTTP route latency percentiles (P50 / P95 / P99), status counts, and <code>Server-Timing: app;dur=&lt;ms&gt;</code> response telemetry.</p></div>
        $|<div class="heading-actions"><a class="button-link secondary-button" href="\{SITE_METRICS_JSON_PATH}?sort=\{sort_by}">JSON snapshot</a>
        $|<form method="post" action="\{SITE_METRICS_RESET_PATH}"><input type="hidden" name="csrf_token" value="\{csrf}"><button class="secondary-button" type="submit">Reset counters</button></form></div></div>
      if was_reset {
        b <+
          "<p class=\"settings-success\" role=\"status\">Performance counters reset.</p>"
      }
      b <+
        $|<section class="panel" aria-label="Overview"><h2>Overview</h2><dl class="metrics-overview">
        $|<div><dt>Total requests</dt><dd><strong>\{snapshot.total_requests.to_string()}</strong></dd></div>
        $|<div><dt>Overall P50 / P95 / P99</dt><dd><strong>\{snapshot.p50_ms.to_string()} ms</strong> / <strong>\{snapshot.p95_ms.to_string()} ms</strong> / <strong>\{snapshot.p99_ms.to_string()} ms</strong></dd></div>
        $|<div><dt>Peak latency</dt><dd>\{snapshot.max_ms.to_string()} ms</dd></div>
        $|<div><dt>Responses (2xx / 3xx / 4xx / 5xx)</dt><dd>\{snapshot.status_2xx.to_string()} / \{snapshot.status_3xx.to_string()} / \{snapshot.status_4xx.to_string()} / \{snapshot.status_5xx.to_string()}</dd></div>
        $|<div><dt>5xx error rate</dt><dd>\{format_error_rate(snapshot.status_5xx, snapshot.total_requests)}</dd></div>
        $|<div><dt>Uptime / Tracked routes</dt><dd>\{format_uptime(snapshot.uptime_ms)} · \{snapshot.tracked_routes.to_string()} routes</dd></div>
        $|</dl></section>
        $|<section class="panel" aria-label="Route latency breakdown"><h2>Route latency breakdown</h2>
        $|<p class="muted">Sort by: \{render_sort_link(sort_by, "p95", "P95")} · \{render_sort_link(sort_by, "p99", "P99")} · \{render_sort_link(sort_by, "max", "Max")} · \{render_sort_link(sort_by, "count", "Requests")} · \{render_sort_link(sort_by, "errors", "Errors")}</p>
      if snapshot.routes.is_empty() {
        b <+ "<p class=\"muted\">No HTTP requests recorded yet.</p>"
      } else {
        b <+
          "<div class=\"table-frame\"><div class=\"table-scroll\"><table><thead><tr><th scope=\"col\">Route</th><th scope=\"col\">Requests</th><th scope=\"col\">P50</th><th scope=\"col\">P95</th><th scope=\"col\">P99</th><th scope=\"col\">Max</th><th scope=\"col\">Mean</th><th scope=\"col\">4xx</th><th scope=\"col\">5xx</th></tr></thead><tbody>"
        for r in snapshot.routes {
          b <+
            "<tr><td><code>\{r.method_name} \{r.route}</code></td><td>\{r.count.to_string()}</td><td>\{r.p50_ms.to_string()} ms</td><td><strong>\{r.p95_ms.to_string()} ms</strong></td><td>\{r.p99_ms.to_string()} ms</td><td>\{r.max_ms.to_string()} ms</td><td>\{r.mean_ms.to_string()} ms</td><td>\{r.status_4xx.to_string()}</td><td>\{r.status_5xx.to_string()}</td></tr>"
        }
        b <+ "</tbody></table></div></div>"
      }
      b <+
        "</section><section class=\"panel\" aria-label=\"Hourly latency trend\"><h2>Hourly latency trend (last 24 hours)</h2>"
      if snapshot.hourly_buckets.is_empty() {
        b <+ "<p class=\"muted\">No hourly trend buckets recorded yet.</p>"
      } else {
        b <+
          "<div class=\"table-frame\"><div class=\"table-scroll\"><table><thead><tr><th scope=\"col\">Hour</th><th scope=\"col\">Requests</th><th scope=\"col\">P50</th><th scope=\"col\">P95</th><th scope=\"col\">P99</th><th scope=\"col\">Max</th><th scope=\"col\">5xx</th></tr></thead><tbody>"
        for h in snapshot.hourly_buckets {
          b <+
            "<tr><td>\{@web_ui.timestamp(format_utc_datetime(h.bucket_start_ms), time_zone=actor.time_zone)}</td><td>\{h.count.to_string()}</td><td>\{h.p50_ms.to_string()} ms</td><td><strong>\{h.p95_ms.to_string()} ms</strong></td><td>\{h.p99_ms.to_string()} ms</td><td>\{h.max_ms.to_string()} ms</td><td>\{h.status_5xx.to_string()}</td></tr>"
        }
        b <+ "</tbody></table></div></div>"
      }
      b <+
        "</section><section class=\"panel\" aria-label=\"Recent slow requests\"><h2>Recent slow requests (≥ \{snapshot.slow_threshold_ms.to_string()} ms)</h2>"
      if snapshot.recent_slow.is_empty() {
        b <+
          "<p class=\"muted\">No requests took \{snapshot.slow_threshold_ms.to_string()} ms or longer since the last reset.</p>"
      } else {
        b <+
          "<div class=\"table-frame\"><div class=\"table-scroll\"><table><thead><tr><th scope=\"col\">Time</th><th scope=\"col\">Route</th><th scope=\"col\">Status</th><th scope=\"col\">Duration</th></tr></thead><tbody>"
        for item in snapshot.recent_slow {
          b <+
            "<tr><td>\{@web_ui.timestamp(format_utc_datetime(item.timestamp_ms), time_zone=actor.time_zone)}</td><td><code>\{item.method_name} \{item.route}</code></td><td>\{item.status.to_string()}</td><td><strong>\{item.duration_ms.to_string()} ms</strong></td></tr>"
        }
        b <+ "</tbody></table></div></div>"
      }
      b <+ "</section>"
    }),
    body_class="site-metrics",
    current_user=Some(actor),
    navigation=SiteNavigation("metrics"),
  )
}
