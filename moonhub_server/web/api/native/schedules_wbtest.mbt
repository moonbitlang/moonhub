///|
async test "native schedule settings accept repeated enable and disable" {
  @web_testkit.with_server(native_test_module, (port, pool, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "schedules", "execute", 1,
    )
    let path = "/repos/alice/demo/schedules"
    for enabled in [true, true, false] {
      let (status, result) = @http_test.api_request(
        port,
        path,
        token,
        Some({ "enabled": enabled }),
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      assert_true(result is { "ok": true, .. })
      let (status, settings) = @http_test.api_request(
        port,
        path,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      assert_true(
        settings is { "enabled": value, "last_error": Null, .. } &&
        value == ToJson::to_json(enabled),
      )
    }
  })
}
