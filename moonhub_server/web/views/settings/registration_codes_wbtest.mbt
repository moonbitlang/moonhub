///|
async test "registration-code history supports search, status filtering and bounded pages" {
  @page_test.with_test_app(site_settings_module, (port, pool, sessions) => {
    let admin = sessions.admin
    let actor = @identity.active_user_by_name(pool, "admin")
    @identity.generate_registration_codes(pool, actor, 30, "Design & QA")
    let path = "/-/admin/settings/registration-codes"
    let first = @identity.list_registration_codes(pool, actor)
    assert_eq(first.total, 30L)
    assert_eq(first.codes.length(), 25)
    let oldest = @identity.list_registration_codes(pool, actor, page=2L).codes[4]
    ignore(@db_test.redeem_code_as_bob(pool, oldest.id))
    let (filtered, body) = @http_test.http_get_path_with_cookie(
      port,
      path + "?q=design%20%26%20qa&status=available",
      admin,
    )
    assert_eq(filtered.code, 200)
    assert_true(body.contains("Showing 1–25 of 29 codes"))
    assert_true(
      body.contains("q=design%20%26%20qa&amp;status=available&amp;page=2"),
    )
    assert_true(!body.contains(oldest.code))
    let (last, body) = @http_test.http_get_path_with_cookie(
      port,
      path + "?q=design%20%26%20qa&status=available&page=999",
      admin,
    )
    assert_eq(last.code, 200)
    assert_true(body.contains("Showing 26–29 of 29 codes"))
    let (redeemed, body) = @http_test.http_get_path_with_cookie(
      port,
      path + "?q=BOB&status=used",
      admin,
    )
    assert_eq(redeemed.code, 200)
    assert_true(body.contains(oldest.code))
    assert_true(body.contains("Showing 1 of 1 code"))
    let (none, body) = @http_test.http_get_path_with_cookie(
      port,
      path + "?q=unknown",
      admin,
    )
    assert_eq(none.code, 200)
    assert_true(body.contains("No matching codes"))
  })
}
