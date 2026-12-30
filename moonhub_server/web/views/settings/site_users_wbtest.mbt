///|
async test "site administrators grant access to an existing user from site settings" {
  @page_test.with_test_app(site_settings_module, (port, _, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let admin = sessions.admin
    let path = "/-/admin/settings/users"
    let promotion = path + "/2/promote"
    let (settings, sidebar) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/settings/ssh", admin,
    )
    assert_eq(settings.code, 200)
    assert_true(sidebar.contains("href=\"\{path}\""))

    let (lookup, result) = @http_test.http_get_path_with_cookie(
      port,
      path + "?username=bob",
      admin,
    )
    assert_eq(lookup.code, 200)
    assert_eq(lookup.headers.get("cache-control"), Some("no-store"))
    assert_true(result.contains("<h2 id=\"site-user-account\">Bob</h2>"))
    assert_true(result.contains("<code>@bob</code>"))
    assert_true(result.contains("action=\"\{promotion}\""))
    assert_true(result.contains("Make site administrator"))
    let csrf = @http_test.extract_attr(
      result, "name=\"csrf_token\"", "value=\"",
    )
    let (before, _) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/settings/ssh", bob,
    )
    assert_eq(before.code, 403)

    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      promotion,
      "csrf_token=\{csrf}",
      admin,
    )
    assert_eq(saved.code, 303)
    let location = saved.headers.get("location").unwrap()
    assert_eq(location, path + "?username=bob&granted=1")
    let (confirmed, body) = @http_test.http_get_path_with_cookie(
      port, location, admin,
    )
    assert_eq(confirmed.code, 200)
    assert_true(body.contains("Site administrator access granted."))
    assert_true(body.contains("<code>@bob</code>"))
    assert_true(!body.contains("Make site administrator"))

    let (repeated, _) = @http_test.http_post_path_with_cookie(
      port,
      promotion,
      "csrf_token=\{csrf}",
      admin,
    )
    assert_eq(repeated.code, 303)
    let (after, _) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/settings/ssh", bob,
    )
    assert_eq(after.code, 200)
    let (unrelated, _) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/settings/ssh", alice,
    )
    assert_eq(unrelated.code, 403)
  })
}

///|
async test "site administrator grants require the correct session and an active target" {
  @page_test.with_test_app(site_settings_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let admin = sessions.admin
    let path = "/-/admin/settings/users"
    let promotion = path + "/2/promote"
    let (anonymous, _) = @http_test.http_get_path(port, path)
    assert_eq(anonymous.code, 303)
    let (forbidden, _) = @http_test.http_get_path_with_cookie(
      port,
      path + "?username=bob",
      alice,
    )
    assert_eq(forbidden.code, 403)
    let alice_csrf = @web_context.form_csrf_token(alice.value, promotion)
    let (denied, _) = @http_test.http_post_path_with_cookie(
      port,
      promotion,
      "csrf_token=\{alice_csrf}",
      alice,
    )
    assert_eq(denied.code, 403)

    let (missing, message) = @http_test.http_get_path_with_cookie(
      port,
      path + "?username=unknown",
      admin,
    )
    assert_eq(missing.code, 200)
    assert_true(message.contains("No active user found."))
    assert_true(!message.contains("Make site administrator"))
    let (_, other_target) = @http_test.http_get_path_with_cookie(
      port,
      path + "?username=alice",
      admin,
    )
    let other_csrf = @http_test.extract_attr(
      other_target, "name=\"csrf_token\"", "value=\"",
    )
    let (_, result) = @http_test.http_get_path_with_cookie(
      port,
      path + "?username=bob",
      admin,
    )
    let csrf = @http_test.extract_attr(
      result, "name=\"csrf_token\"", "value=\"",
    )
    let other_session = pool.with_transaction(tx => {
      @web_context.session_cookie(
        @identity.create_session_token(tx, @domain.UserId::new(3L)),
      )
    })
    for
      (token, cookie) in [
        ("", admin),
        (other_csrf, admin),
        (csrf, other_session),
      ] {
      let (rejected, _) = @http_test.http_post_path_with_cookie(
        port,
        promotion,
        "csrf_token=\{token}",
        cookie,
      )
      assert_eq(rejected.code, 403)
    }
    assert_true(!@identity.active_user_by_name(pool, "bob").is_site_admin)
    @db_test.set_user_status(pool, @db_test.bob_id, "disabled")
    let (inactive, _) = @http_test.http_post_path_with_cookie(
      port,
      promotion,
      "csrf_token=\{csrf}",
      admin,
    )
    assert_eq(inactive.code, 404)
    let (_, disabled) = @http_test.http_get_path_with_cookie(
      port,
      path + "?username=bob",
      admin,
    )
    assert_true(disabled.contains("No active user found."))
    assert_true(!disabled.contains("Make site administrator"))
  })
}
