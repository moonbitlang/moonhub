///|
async test "users change their own display name and never their username" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let (page, body) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/profile", alice,
    )
    assert_eq(page.code, 200)
    assert_true(body.contains("value=\"alice\" readonly=\"\""))
    assert_true(body.contains("value=\"Alice\""))
    assert_true(body.contains("cannot be changed"))
    assert_true(body.contains("No email on file."))
    assert_true(body.contains("title=\"Profile\" aria-current=\"page\""))
    let token = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/settings/profile",
      "csrf_token=\{token}&name_key=bob&is_site_admin=1&username=root&display_name=Alice%20Liddell",
      alice,
    )
    assert_eq(saved.code, 303)
    assert_true(
      saved.headers.get("location") is Some("/-/settings/profile?saved=1"),
    )
    let updated = @identity.active_user_by_name(pool, "alice")
    assert_eq(updated.display_name, "Alice Liddell")
    assert_eq(updated.name_key, "alice")
    assert_true(!updated.is_site_admin)
    assert_eq(@identity.active_user_by_name(pool, "bob").display_name, "Bob")
    assert_eq(
      @identity.active_user_by_name(pool, "admin").display_name,
      "Admin",
    )
    assert_eq(
      @identity.get_team_by_name_key(pool, "alice").unwrap().display_name,
      "Alice Liddell",
    )
    let (list, list_body) = @http_test.http_get_path_with_cookie(
      port, "/-/teams", alice,
    )
    assert_eq(list.code, 200)
    assert_true(list_body.contains("Alice Liddell"))
    let (_, saved_body) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/profile?saved=1", alice,
    )
    assert_true(saved_body.contains("Profile saved."))
    assert_true(saved_body.contains("value=\"Alice Liddell\""))
  })
}
