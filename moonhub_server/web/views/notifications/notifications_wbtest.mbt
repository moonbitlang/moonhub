///|
async test "inbox count and settings require a session and scoped CSRF" {
  @page_test.with_test_app(notifications_module, (port, pool, sessions) => {
    let path = "/-/notifications"
    let (anonymous, _) = @http_test.http_get_path(port, path)
    assert_eq(anonymous.code, 303)
    let (count, body) = @http_test.http_get_path_with_cookie(
      port,
      path + "/count",
      sessions.alice,
    )
    assert_eq(count.code, 200)
    assert_eq(body, "0")
    let (response, html) = @http_test.http_get_path_with_cookie(
      port,
      path + "?settings=1",
      sessions.alice,
    )
    assert_eq(response.code, 200)
    assert_eq(response.headers.get("cache-control"), Some("no-store"))
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    for (cookie, status) in [(sessions.bob, 403), (sessions.alice, 303)] {
      let (result, _) = @http_test.http_post_path_with_cookie(
        port,
        path + "/settings",
        "csrf_token=\{csrf}&email=on",
        cookie,
      )
      assert_eq(result.code, status)
    }
    assert_true(
      @collaboration.notification_email_enabled(
        pool,
        @identity.active_user_by_name(pool, "alice"),
      ),
    )
  })
}
