///|
const SITE_METRICS_PATH : String = "/-/admin/settings/metrics"

///|
const SITE_METRICS_JSON_PATH : String = "/-/admin/settings/metrics.json"

///|

///|
const SITE_METRICS_RESET_PATH : String = "/-/admin/settings/metrics/reset"

///|
async test "performance metrics page and JSON enforce site admin access and emit Server-Timing" {
  @web_testkit.with_server(app_module, (port, _, sessions) => {
    let alice = sessions.alice
    let admin = sessions.admin
    // Public and authenticated requests receive Server-Timing headers.
    let (home, _) = @http_test.http_get_path(port, "/")
    assert_eq(home.code, 200)
    let home_timing = home.headers.get("server-timing").unwrap_or("")
    assert_true(home_timing.contains("app;dur="), msg=home_timing)

    let (missing, _) = @http_test.http_get_path(port, "/nonexistent-owner/demo")
    assert_eq(missing.code, 404)
    assert_true(
      missing.headers.get("server-timing").unwrap_or("").contains("app;dur="),
    )

    // Anonymous and non-admin callers cannot access metrics HTML, JSON or reset.
    let (anon_html, _) = @http_test.http_get_path(port, SITE_METRICS_PATH)
    assert_eq(anon_html.code, 303)
    let (anon_json, _) = @http_test.http_get_path(port, SITE_METRICS_JSON_PATH)
    assert_eq(anon_json.code, 303)
    let (alice_html, _) = @http_test.http_get_path_with_cookie(
      port,
      SITE_METRICS_PATH,
      alice,
    )
    assert_eq(alice_html.code, 403)
    let (alice_json, _) = @http_test.http_get_path_with_cookie(
      port,
      SITE_METRICS_JSON_PATH,
      alice,
    )
    assert_eq(alice_json.code, 403)
    let alice_csrf = @web_context.form_csrf_token(
      alice.value,
      SITE_METRICS_RESET_PATH,
    )
    let (alice_reset, _) = @http_test.http_post_path_with_cookie(
      port,
      SITE_METRICS_RESET_PATH,
      "csrf_token=\{alice_csrf}",
      alice,
    )
    assert_eq(alice_reset.code, 403)

    // Site administrator views sidebar link, normalized route table and JSON snapshot.
    let (page, html) = @http_test.http_get_path_with_cookie(
      port,
      SITE_METRICS_PATH,
      admin,
    )
    assert_eq(page.code, 200)
    assert_eq(page.headers.get("cache-control"), Some("no-store"))
    assert_true(
      page.headers.get("server-timing").unwrap_or("").contains("app;dur="),
    )
    assert_true(html.contains("<h1>Performance</h1>"))
    assert_true(html.contains("Recent slow requests (≥ 250 ms)"))
    assert_true(html.contains("href=\"\{SITE_METRICS_PATH}\""))
    assert_true(html.contains("<code>GET /</code>"))
    assert_true(html.contains("<code>GET /:owner/:repo</code>"))
    assert_false(html.contains("nonexistent-owner"))

    let (json_res, json_body) = @http_test.http_get_path_with_cookie(
      port,
      SITE_METRICS_JSON_PATH,
      admin,
    )
    assert_eq(json_res.code, 200)
    assert_eq(json_res.headers.get("cache-control"), Some("no-store"))
    assert_true(json_body.contains("\"total_requests\""))
    assert_true(json_body.contains("\"/:owner/:repo\""))
    assert_true(json_body.contains("\"hourly_buckets\""))

    // CSRF-protected reset clears counters and redirects cleanly.
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let (reset_res, _) = @http_test.http_post_path_with_cookie(
      port,
      SITE_METRICS_RESET_PATH,
      "csrf_token=\{csrf}",
      admin,
    )
    assert_eq(reset_res.code, 303)
    assert_eq(
      reset_res.headers.get("location"),
      Some("\{SITE_METRICS_PATH}?reset=1"),
    )
    let (after_page, after_html) = @http_test.http_get_path_with_cookie(
      port,
      "\{SITE_METRICS_PATH}?reset=1",
      admin,
    )
    assert_eq(after_page.code, 200)
    assert_true(after_html.contains("Performance counters reset."))
  })
}
