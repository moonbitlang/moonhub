///|
async test "workspace shell selects the team view and keeps private actions authorized" {
  @page_test.with_test_app(namespace_module, (port, _, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    for tab in ["repositories", "members", "invitations"] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port,
        "/workshop?tab=\{tab}",
        alice,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains("id=\"app-sidebar\""))
      assert_true(body.contains("id=\"main-content\""))
      let label = match tab {
        "repositories" => "Organization repositories"
        "members" => "Members"
        _ => "Invitations"
      }
      assert_true(body.contains("title=\"\{label}\" aria-current=\"page\""))
      assert_true(!body.contains("aria-label=\"Site settings\""))
      assert_true(!body.contains(alice.value))
    }
    let (bad, _) = @http_test.http_get_path_with_cookie(
      port, "/workshop?tab=unknown", alice,
    )
    assert_eq(bad.code, 400)
    let (denied, body) = @http_test.http_get_path_with_cookie(
      port, "/workshop?tab=members", bob,
    )
    assert_eq(denied.code, 403)
    assert_true(!body.contains("id=\"team-members\""))
  })
}

///|
async test "invalid invitation forms retain entered values in the invitations view" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let csrf = @web_context.form_csrf_token(
      alice.value,
      "team-invite:\{workshop.id}",
    )
    let (response, body) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations",
      "csrf_token=\{csrf}&email=guest@example.com&name_key=INVALID&display_name=%3CGuest%3E&role=admin",
      alice,
    )
    assert_eq(response.code, 400)
    assert_true(body.contains("title=\"Invitations\" aria-current=\"page\""))
    assert_true(body.contains("value=\"guest@example.com\""))
    assert_true(body.contains("value=\"admin\" selected"))
    assert_true(body.contains("role=\"alert\""))
    let (missing, missing_body) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations",
      "csrf_token=\{csrf}&email=guest@example.com&name_key=guest&role=member",
      alice,
    )
    assert_eq(missing.code, 400)
    assert_true(missing_body.contains("value=\"guest@example.com\""))
    assert_true(
      missing_body.contains(
        "No active account matches this email address or username.",
      ),
    )
  })
}

///|
async test "successful invitation submission returns to its list with distinct acceptance and delivery states" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let csrf = @web_context.form_csrf_token(
      alice.value,
      "team-invite:\{workshop.id}",
    )
    ignore(@db_test.set_bob_address(pool))
    let (response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations",
      "csrf_token=\{csrf}&email=bob@example.com",
      alice,
    )
    assert_eq(response.code, 303)
    assert_true(
      response.headers.get("location")
      is Some("/workshop?tab=invitations&notice=invited"),
    )
    let (page, body) = @http_test.http_get_path_with_cookie(
      port, "/workshop?tab=invitations&notice=invited", alice,
    )
    assert_eq(page.code, 200)
    assert_true(body.contains("Invitation created."))
    assert_true(
      body.contains(
        "data-state=\"sent\" data-tone=\"pending\">Awaiting acceptance",
      ),
    )
    assert_true(body.contains("data-delivery=\"pending\">Queued"))
  })
}
