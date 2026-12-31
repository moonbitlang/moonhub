///|
async test "webhook API enforces manager permissions and never returns secrets" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "Webhook API", "write", 1,
    )
    let read = @identity.create_access_token(
      pool, actor, "Webhook read", "read", 1,
    )
    let hooks = "/repos/alice/demo/hooks"
    let prefix = "/-/api/v1"
    let (invalid, error) = @http_test.api_request(
      port,
      hooks,
      token,
      Some({
        "url": "https://example.com/hook",
        "secret": "0123456789abcdef",
        "events": ["push"],
        "version": "1",
      }),
      prefix~,
    )
    assert_eq(invalid, 400)
    assert_false(error.stringify().contains("0123456789abcdef"))
    assert_true(
      @http_test.api_request(port, hooks, read, None, prefix~).1
      is { "items": [], .. },
    )
    let base = "http://127.0.0.1:\{port}"
    let client = @http.ClientConnection(base)
    defer client.close()
    let response = client
      ..request(Post, "/-/api/v1/repos/alice/demo/hooks", extra_headers={
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      })
      ..write(
        @utf8.encode(
          (
            {
              "url": "https://example.com/hook",
              "secret": "0123456789abcdef",
              "events": ["review", "push", "review"],
              "active": true,
            } : Json).stringify(),
        ),
      )
      .end_request()
    assert_eq(response.code, 200)
    let body = client.text.read_all()
    assert_false(body.contains("0123456789abcdef"))
    assert_true(body.contains("example.com"))
    assert_true(
      @http_test.api_request(port, hooks, read, None, prefix~).1
      is { "items": [{ "events": ["push", "review"], .. }], .. },
    )
    let (edit, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/webhooks/1", alice,
    )
    assert_eq(edit.code, 200)
    for kind in ["push", "review"] {
      assert_true(html.contains("name=\"event_\{kind}\" value=\"1\" checked"))
    }
    assert_false(html.contains("name=\"event_issue\" value=\"1\" checked"))
    let deliveries = hooks + "/1/deliveries"
    for path in [hooks + "/1/ping", deliveries + "/1/redeliver"] {
      assert_eq(
        @http_test.api_request(
          port,
          path,
          token,
          Some({ "extra": true }),
          prefix~,
        ).0,
        400,
      )
    }
    assert_true(
      @http_test.api_request(port, deliveries, read, None, prefix~).1
      is { "items": [], .. },
    )
    assert_eq(
      @http_test.api_request(
        port,
        hooks + "/1/ping",
        token,
        None,
        verb=Post,
        prefix~,
      ).0,
      200,
    )
    let client = @http.ClientConnection(base)
    defer client.close()
    let response = client
      ..request(Post, "/-/api/v1/repos/alice/demo/hooks/1/ping", extra_headers={
        "Authorization": "Bearer " + read,
        "Content-Type": "application/json",
      })
      ..write(@utf8.encode("{}"))
      .end_request()
    assert_eq(response.code, 403)
    ignore(client.read_all())
    let client = @http.ClientConnection(base)
    defer client.close()
    let response = client
      ..request(Get, "/-/api/v1/repos/alice/demo/hooks/1/deliveries", extra_headers={
        "Authorization": "Bearer " + read,
      })
      .end_request()
    assert_eq(response.code, 200)
    assert_false(client.text.read_all().contains("0123456789abcdef"))
  })
}
