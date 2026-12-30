///|
async test "site admins can generate and list registration codes with independent mnemonics" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let admin = sessions.admin
    let path = "/-/admin/settings/registration-codes"
    let (denied, _) = @http_test.http_get_path_with_cookie(port, path, alice)
    assert_eq(denied.code, 403)
    let (denied, _) = @http_test.http_post_path_with_cookie(
      port, path, "count=2", alice,
    )
    assert_eq(denied.code, 403)
    let (page, body) = @http_test.http_get_path_with_cookie(
      port,
      path + "?new=1",
      admin,
    )
    assert_eq(page.code, 200)
    assert_eq(page.headers.get("cache-control"), Some("no-store"))
    assert_true(body.contains("name=\"csrf_token\""))
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let (unprotected, _) = @http_test.http_post_path_with_cookie(
      port, path, "count=2", admin,
    )
    assert_eq(unprotected.code, 403)
    let (limited, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}&count=101",
      admin,
    )
    assert_eq(limited.code, 400)
    let (generated, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}&count=2&mnemonic=Workshop%20guests",
      admin,
    )
    assert_eq(generated.code, 303)
    let actor = @identity.active_user_by_name(pool, "admin")
    let codes = @identity.list_registration_codes(pool, actor).codes
    assert_eq(codes.length(), 2)
    assert_true(codes[0].code != codes[1].code)
    assert_true(codes.iter().all(code => code.mnemonic == "Workshop guests"))
    let edit = "\{path}/\{codes[0].id}"
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      edit,
      "csrf_token=\{csrf}&operation=save&mnemonic=Alice%20Liddell",
      admin,
    )
    assert_eq(saved.code, 303)
    let (revoked, _) = @http_test.http_post_path_with_cookie(
      port,
      edit,
      "csrf_token=\{csrf}&operation=revoke",
      admin,
    )
    assert_eq(revoked.code, 303)
    let (_, listed) = @http_test.http_get_path_with_cookie(port, path, admin)
    assert_true(listed.contains(codes[0].code))
    assert_true(listed.contains("Alice Liddell"))
    assert_true(listed.contains("Workshop guests"))
    assert_true(listed.contains("Revoked"))
    let (registration, html) = @http_test.http_get_path(port, "/-/register")
    assert_eq(registration.code, 200)
    assert_true(html.contains("name=\"csrf_token\""))
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let (redeem, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/register",
      "csrf_token=\{csrf}&code=\{codes[0].code}&email=visitor@example.com",
      registration.cookies[0],
    )
    assert_eq(redeem.code, 400)
  })
}
