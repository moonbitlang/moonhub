///|
async test "SSH key settings require a full active login" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    for
      path in [
        "/-/settings/ssh-keys", "/-/settings/ssh-keys/new", "/-/settings/ssh-keys/1/revoke",
      ] {
      let (response, _) = @http_test.http_get_path(port, path)
      assert_eq(response.code, 303)
      assert_true(response.headers.get("location") is Some("/-/login"))
    }
    @db_test.set_user_status(pool, @db_test.alice_id, "disabled")
    let (disabled, _) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/ssh-keys", alice,
    )
    assert_eq(disabled.code, 303)
    assert_true(disabled.headers.get("location") is Some("/-/login"))
  })
  with_production_test_app((_, port, _) => {
    let invitation = @http_test.login_test_user(
      port, test_auth_name_key, test_auth_password,
    )
    let (response, _) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/ssh-keys/new", invitation,
    )
    assert_eq(response.code, 303)
    assert_true(response.headers.get("location") is Some("/-/change-password"))
  })
}
