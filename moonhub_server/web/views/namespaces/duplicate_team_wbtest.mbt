///|
async test "duplicate teams preserve the original team and owner" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let admin = sessions.admin
    let csrf = @web_context.form_csrf_token(admin.value, "team-create")
    let form = "csrf_token=\{csrf}&name_key=organization&display_name=Original"
    let (created, _) = @http_test.http_post_path_with_cookie(
      port, "/-/orgs", form, admin,
    )
    assert_eq(created.code, 303)
    let (duplicate, body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/orgs",
      "csrf_token=\{csrf}&name_key=organization&display_name=Changed",
      admin,
    )
    assert_eq(duplicate.code, 400)
    assert_true(body.contains("organization already exists"))
    assert_true(!body.contains("sql="))
    let team = @identity.get_team_by_name_key(pool, "organization").unwrap()
    assert_eq(team.display_name, "Original")
    let members = @identity.list_team_members(pool, team)
    assert_eq(members.length(), 1)
    assert_eq(members[0].name_key, "admin")
    assert_eq(members[0].role, "owner")
  })
}
