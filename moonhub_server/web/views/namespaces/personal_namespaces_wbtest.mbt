///|
async test "a personal namespace is not a team anywhere in the product" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let admin = sessions.admin
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/-/orgs", alice,
    )
    assert_eq(response.code, 200)
    // The directory lists organizations only.
    assert_true(body.contains("href=\"/workshop\""))
    assert_true(!body.contains("href=\"/alice\""))
    assert_true(!body.contains(">Personal</td>"))
    let (bob_page, bob_body) = @http_test.http_get_path_with_cookie(
      port, "/-/orgs", bob,
    )
    assert_eq(bob_page.code, 200)
    assert_true(bob_body.contains("href=\"/squad\""))
    assert_true(!bob_body.contains("href=\"/workshop\""))
    // Team membership and invitations stay private to members while the
    // default repository listing remains readable without management controls.
    let (outside_repos, outside_repos_body) = @http_test.http_get_path_with_cookie(
      port, "/workshop", bob,
    )
    assert_eq(outside_repos.code, 200)
    assert_true(outside_repos_body.contains(">Repositories</h2>"))
    assert_true(!outside_repos_body.contains(">Members<"))
    assert_true(!outside_repos_body.contains(">Invitations<"))
    assert_true(!outside_repos_body.contains("/workshop/-/repositories/new"))
    for path in ["/workshop?tab=members", "/workshop?tab=invitations"] {
      let (outside, _) = @http_test.http_get_path_with_cookie(port, path, bob)
      assert_eq(outside.code, 403, msg=path)
    }
    // The namespace home lists repositories and no team management.
    let (home, home_body) = @http_test.http_get_path_with_cookie(
      port, "/alice", alice,
    )
    assert_eq(home.code, 200)
    assert_true(home_body.contains(">Repositories</h2>"))
    assert_true(!home_body.contains(">Members<"))
    assert_true(!home_body.contains(">Invitations<"))
    assert_true(!home_body.contains("Invite member"))
    assert_true(!home_body.contains("aria-label=\"Organization\""))
    // A visitor reads the same namespace without management actions.
    let (visitor, visitor_body) = @http_test.http_get_path_with_cookie(
      port, "/alice", bob,
    )
    assert_eq(visitor.code, 200)
    assert_true(!visitor_body.contains("/alice/-/repositories/new"))
    // An organization team keeps its member and invitation views.
    let (team_page, team_body) = @http_test.http_get_path_with_cookie(
      port, "/workshop?tab=members", alice,
    )
    assert_eq(team_page.code, 200)
    assert_true(team_body.contains(">Members<"))
    // Personal namespaces expose no team management endpoints.
    for
      path in [
        "/alice/-/invitations", "/alice/-/invitations/1/revoke", "/alice/-/invitations/1/resend",
      ] {
      let (denied, _) = @http_test.http_post_path_with_cookie(
        port, path, "email=guest@example.com&name_key=guest&display_name=Guest",
        alice,
      )
      assert_eq(denied.code, 404, msg=path)
    }
    let (credentials, _) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/-/invitations/1/credentials",
      "csrf_token=\{@web_context.form_csrf_token(admin.value, "invitation-credentials:1")}",
      admin,
    )
    assert_eq(credentials.code, 404)
    // The same endpoints keep working for an organization team.
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let invite_csrf = @web_context.form_csrf_token(
      alice.value,
      "team-invite:\{workshop.id}",
    )
    let (org_invite, _) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations",
      "csrf_token=\{invite_csrf}&email=bob&role=member",
      alice,
    )
    assert_eq(org_invite.code, 303)
    // Identity layer also rejects inviting into a personal namespace directly.
    let alice_user = @identity.active_user_by_name(pool, "alice")
    let alice_personal = @identity.get_team_by_name_key(pool, "alice").unwrap()
    try
      ignore(
        @identity.invite_team_member(
          pool, alice_user, alice_personal, "bob", "member",
        ),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("personal namespace must reject invite_team_member")
    }
  })
}
