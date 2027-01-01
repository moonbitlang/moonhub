///|
test "route template normalization collapses dynamic IDs and private names" {
  assert_eq(normalize_route_template("/"), "/")
  assert_eq(normalize_route_template("/alice"), "/:owner")
  assert_eq(normalize_route_template("/alice/demo"), "/:owner/:repo")
  assert_eq(
    normalize_route_template("/alice/demo/blob/main/src/app.mbt"),
    "/:owner/:repo/blob/*",
  )
  assert_eq(
    normalize_route_template("/alice/demo/tree/feature/deep/path"),
    "/:owner/:repo/tree/*",
  )
  assert_eq(
    normalize_route_template("/alice/demo/commit/0123456789abcdef"),
    "/:owner/:repo/commit/:sha",
  )
  assert_eq(
    normalize_route_template("/alice/demo/commit/0123456789abcdef/diff"),
    "/:owner/:repo/commit/:sha/diff",
  )
  assert_eq(
    normalize_route_template("/alice/demo/commit/0123456789abcdef/diff/files"),
    "/:owner/:repo/commit/:sha/diff/files",
  )
  assert_eq(
    normalize_route_template("/alice/demo/-/browse/refs"),
    "/:owner/:repo/-/browse/refs",
  )
  assert_eq(
    normalize_route_template(
      "/alice/demo/-/browse/0123456789abcdef0123456789abcdef01234567/count",
    ),
    "/:owner/:repo/-/browse/:sha/count",
  )
  assert_eq(
    normalize_route_template(
      "/alice/demo/-/browse/0123456789abcdef0123456789abcdef01234567/history",
    ),
    "/:owner/:repo/-/browse/:sha/history",
  )
  assert_eq(
    normalize_route_template(
      "/alice/demo/-/browse/0123456789abcdef0123456789abcdef01234567/files",
    ),
    "/:owner/:repo/-/browse/:sha/files",
  )
  assert_eq(
    normalize_route_template(
      "/alice/demo/-/browse/0123456789abcdef0123456789abcdef01234567/unknown",
    ),
    "/:owner/:repo/-/browse/*",
  )
  assert_eq(
    normalize_route_template("/alice/demo/merge-requests/42"),
    "/:owner/:repo/merge-requests/:id",
  )
  assert_eq(
    normalize_route_template("/alice/demo/merge-requests/42/files"),
    "/:owner/:repo/merge-requests/:id/files",
  )
  assert_eq(
    normalize_route_template("/alice/demo/issues/new"),
    "/:owner/:repo/issues/new",
  )
  assert_eq(
    normalize_route_template("/alice/demo.git/info/refs"),
    "/:owner/:repo.git/info/refs",
  )
  assert_eq(
    normalize_route_template("/alice/demo.git/git-upload-pack"),
    "/:owner/:repo.git/git-upload-pack",
  )
  assert_eq(
    normalize_route_template("/alice/demo/info/refs"),
    "/:owner/:repo/info/refs",
  )
  assert_eq(
    normalize_route_template("/alice/demo/git-upload-pack"),
    "/:owner/:repo/git-upload-pack",
  )
  assert_eq(
    normalize_route_template("/alice/demo/git-receive-pack"),
    "/:owner/:repo/git-receive-pack",
  )
  assert_eq(
    normalize_route_template("/-/api/v1/repos/alice/demo/mrs/17"),
    "/-/api/v1/repos/:owner/:repo/mrs/:id",
  )
  assert_eq(
    normalize_route_template("/-/api/v1/repos/alice/demo"),
    "/-/api/v1/repos/:owner/:repo",
  )
  assert_eq(normalize_route_template("/-/api/v1/repos"), "/-/api/v1/repos")
  assert_eq(normalize_route_template("/-/api/v1/user"), "/-/api/v1/user")
  assert_eq(
    normalize_route_template("/api/v3/repos/alice/demo/releases"),
    "/api/v3/repos/:owner/:repo/releases",
  )
  assert_eq(normalize_route_template("/api/graphql"), "/api/graphql")
  assert_eq(
    normalize_route_template("/-/admin/settings/metrics"),
    "/-/admin/settings/metrics",
  )
  assert_eq(
    normalize_route_template("/-/admin/settings/metrics.json"),
    "/-/admin/settings/metrics.json",
  )
  assert_eq(
    normalize_route_template("/-/admin/settings/users/7/promote"),
    "/-/admin/settings/users/:id/promote",
  )
  assert_eq(
    normalize_route_template("/\{@domain.PUBLIC_ASSETS_OWNER}/app.css"),
    "/\{@domain.PUBLIC_ASSETS_OWNER}/*",
  )
}

///|
test "http metrics computes exact percentiles, hourly buckets, slow samples and caps cardinality" {
  let wall : Ref[Int64] = { val: 1_767_000_000_000L, }
  let metrics = HttpMetrics::new(
    slow_threshold_ms=250L,
    now_wall_ms=() => wall.val,
    now_mono_ms=() => wall.val,
  )
  for i = 1; i <= 100; i = i + 1 {
    metrics.record("GET", "/:owner/:repo", 200, i.to_int64())
  }
  metrics.record("GET", "/", 200, 12L)
  metrics.record("GET", "/", 404, 15L)
  metrics.record("POST", "/:owner/:repo/issues", 500, 420L)
  wall.val += 3_600_000L
  metrics.record("GET", "/", 200, 310L)

  let snap = metrics.snapshot(sort_by="p95")
  assert_eq(snap.total_requests, 104L)
  assert_eq(snap.status_2xx, 102L)
  assert_eq(snap.status_4xx, 1L)
  assert_eq(snap.status_5xx, 1L)
  assert_eq(snap.max_ms, 420L)
  assert_eq(snap.hourly_buckets.length(), 2)
  assert_eq(snap.recent_slow.length(), 2)
  assert_eq(snap.recent_slow[0].duration_ms, 310L)
  assert_eq(snap.recent_slow[1].duration_ms, 420L)

  let mut repo_route : RouteMetricsSnapshot? = None
  for route in snap.routes {
    if route.route == "/:owner/:repo" {
      repo_route = Some(route)
    }
  }
  let repo = repo_route.unwrap()
  assert_eq(repo.count, 100L)
  assert_eq(repo.p50_ms, 50L)
  assert_eq(repo.p95_ms, 95L)
  assert_eq(repo.p99_ms, 99L)
  assert_eq(repo.max_ms, 100L)
  assert_eq(repo.mean_ms, 50L)

  // Verify bounded cardinality collapses overflow into <other>.
  for i = 0; i < 300; i = i + 1 {
    metrics.record("GET", "/synthetic/\{i}", 404, 5L)
  }
  let capped = metrics.snapshot()
  assert_true(capped.tracked_routes <= MAX_TRACKED_ROUTES + 1)
  assert_true(capped.routes.iter().any(r => r.route == OVERFLOW_ROUTE))

  // Verify JSON shape and reset behavior.
  let encoded = ToJson::to_json(capped).stringify()
  assert_true(encoded.contains("\"p95_ms\""))
  assert_true(encoded.contains("\"method\""))
  assert_true(encoded.contains("\"hourly_buckets\""))
  assert_true(encoded.contains("\"recent_slow\""))

  metrics.reset()
  let after_reset = metrics.snapshot()
  assert_eq(after_reset.total_requests, 0L)
  assert_eq(after_reset.tracked_routes, 0)
  assert_eq(after_reset.hourly_buckets.length(), 0)
  assert_eq(after_reset.recent_slow.length(), 0)
}
