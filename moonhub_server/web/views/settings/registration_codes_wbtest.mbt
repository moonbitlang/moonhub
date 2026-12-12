///|
async test "site admins can generate and list registration codes with independent mnemonics" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, _, admin) => {
    let path = "/-/admin/settings/registration-codes"
    let (denied, _) = @web_testkit.http_get_path_with_cookie(port, path, alice)
    assert_eq(denied.code, 403)
    let (denied, _) = @web_testkit.http_post_path_with_cookie(
      port, path, "count=2", alice,
    )
    assert_eq(denied.code, 403)
    let (page, body) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?new=1",
      admin,
    )
    assert_eq(page.code, 200)
    assert_eq(page.headers.get("cache-control"), Some("no-store"))
    assert_true(body.contains("name=\"csrf_token\""))
    let csrf = @web_testkit.extract_attr(
      body, "name=\"csrf_token\"", "value=\"",
    )
    let (unprotected, _) = @web_testkit.http_post_path_with_cookie(
      port, path, "count=2", admin,
    )
    assert_eq(unprotected.code, 403)
    let (limited, _) = @web_testkit.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}&count=101",
      admin,
    )
    assert_eq(limited.code, 400)
    let (generated, _) = @web_testkit.http_post_path_with_cookie(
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
    let (saved, _) = @web_testkit.http_post_path_with_cookie(
      port,
      edit,
      "csrf_token=\{csrf}&operation=save&mnemonic=Alice%20Liddell",
      admin,
    )
    assert_eq(saved.code, 303)
    let (revoked, _) = @web_testkit.http_post_path_with_cookie(
      port,
      edit,
      "csrf_token=\{csrf}&operation=revoke",
      admin,
    )
    assert_eq(revoked.code, 303)
    let (_, listed) = @web_testkit.http_get_path_with_cookie(port, path, admin)
    assert_true(listed.contains(codes[0].code))
    assert_true(listed.contains("Alice Liddell"))
    assert_true(listed.contains("Workshop guests"))
    assert_true(listed.contains("Revoked"))
    let (registration, html) = @web_testkit.http_get_path(port, "/-/register")
    assert_eq(registration.code, 200)
    assert_true(html.contains("name=\"csrf_token\""))
    let csrf = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let (redeem, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/register",
      "csrf_token=\{csrf}&code=\{codes[0].code}&email=visitor@example.com",
      registration.cookies[0],
    )
    assert_eq(redeem.code, 400)
  })
}

///|
async test "registration-code history supports search, status filtering and bounded pages" {
  @web_testkit.with_ssh_settings_app((port, pool, _, _, admin) => {
    let actor = @identity.active_user_by_name(pool, "admin")
    @identity.generate_registration_codes(pool, actor, 30, "Design & QA")
    let path = "/-/admin/settings/registration-codes"
    let first = @identity.list_registration_codes(pool, actor)
    assert_eq(first.total, 30L)
    assert_eq(first.codes.length(), 25)
    let oldest = @identity.list_registration_codes(pool, actor, page=2L).codes[4]
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE registration_code SET redeemed_by_user_id = 2, redeemed_at = datetime('now') WHERE id = ?",
          params=[oldest.id],
        ),
      )
    })
    let (filtered, body) = @web_testkit.http_get_path_with_cookie(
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
    let (last, body) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?q=design%20%26%20qa&status=available&page=999",
      admin,
    )
    assert_eq(last.code, 200)
    assert_true(body.contains("Showing 26–29 of 29 codes"))
    let (redeemed, body) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?q=BOB&status=used",
      admin,
    )
    assert_eq(redeemed.code, 200)
    assert_true(body.contains(oldest.code))
    assert_true(body.contains("Showing 1 of 1 code"))
    let (none, body) = @web_testkit.http_get_path_with_cookie(
      port,
      path + "?q=unknown",
      admin,
    )
    assert_eq(none.code, 200)
    assert_true(body.contains("No matching codes"))
  })
}
