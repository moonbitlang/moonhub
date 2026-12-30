///|
async test "a regular user can create a team and invite an existing account" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let (new_team, body) = @http_test.http_get_path_with_cookie(
      port, "/-/teams/new", alice,
    )
    assert_eq(new_team.code, 200)
    assert_true(body.contains("Create team"))
    let (reserved, _) = @http_test.http_post_path_with_cookie(
      port, "/-/teams", "name_key=admin&display_name=Reserved", alice,
    )
    assert_eq(reserved.code, 400)
    let (created, _) = @http_test.http_post_path_with_cookie(
      port, "/-/teams", "name_key=studio&display_name=Studio", alice,
    )
    assert_eq(created.code, 303)
    assert_eq(created.headers.get("location"), Some("/studio"))
    let (team, body) = @http_test.http_get_path_with_cookie(
      port, "/studio?tab=members", alice,
    )
    assert_eq(team.code, 200)
    assert_true(body.contains(">owner<"))
    assert_true(body.contains("Invite member"))
    let (username_invite, _) = @http_test.http_post_path_with_cookie(
      port, "/studio/-/invitations", "email=bob", alice,
    )
    assert_eq(username_invite.code, 303)
    assert_true(@mail.claim_next_email(pool, "team-test") is None)
    let (_, bob_teams) = @http_test.http_get_path_with_cookie(
      port, "/-/teams", bob,
    )
    assert_true(bob_teams.contains("Pending invitations"))
    assert_true(bob_teams.contains("<strong>Studio</strong>"))
    let (unknown, body) = @http_test.http_post_path_with_cookie(
      port, "/studio/-/invitations", "email=guest%40example.com", alice,
    )
    assert_eq(unknown.code, 400)
    assert_true(body.contains("No active account"))
  })
}

///|
async test "a registered user accepts invitations to multiple teams with the same account" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    ignore(@db_test.set_bob_address(pool))
    let (created, _) = @http_test.http_post_path_with_cookie(
      port, "/-/teams", "name_key=studio&display_name=Studio", alice,
    )
    assert_eq(created.code, 303)
    for (team, role) in [("studio", "member"), ("workshop", "admin")] {
      let (sent, body) = @http_test.http_post_path_with_cookie(
        port,
        "/\{team}/-/invitations",
        "email=BOB%40example.com&role=\{role}",
        alice,
      )
      assert_eq(sent.code, 303, msg=body)
    }
    let (duplicate, _) = @http_test.http_post_path_with_cookie(
      port, "/studio/-/invitations", "email=bob%40example.com", alice,
    )
    assert_eq(duplicate.code, 400)
    for _ in 0..<2 {
      let mail = @mail.claim_next_email(pool, "team-test").unwrap()
      assert_eq(mail.to_email, "bob@example.com")
      assert_true(!mail.body.contains("One-time password"))
      @mail.mark_email_delivered(pool, mail, "test-provider")
    }
    for path in ["/studio?tab=members", "/studio?tab=invitations"] {
      let (before, _) = @http_test.http_get_path_with_cookie(port, path, bob)
      assert_eq(before.code, 403, msg=path)
    }
    let (inbox, body) = @http_test.http_get_path_with_cookie(
      port, "/-/teams", bob,
    )
    assert_eq(inbox.code, 200)
    assert_true(body.contains("Pending invitations"))
    assert_true(body.contains("href=\"/squad\""))
    assert_true(!body.contains("href=\"/studio\""))
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let recipient = @identity.active_user_by_name(pool, "bob")
    let pending = @identity.pending_team_invitations(pool, recipient)
    assert_eq(pending.length(), 2)
    for invitation in pending {
      let path = "/-/teams/invitations/\{invitation.id}/accept"
      let other_token = @web_context.form_csrf_token(
        alice.value,
        "accept-team-invitation",
      )
      let (wrong_account, _) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{other_token}",
        alice,
      )
      assert_eq(wrong_account.code, 404)
      let (no_token, _) = @http_test.http_post_path_with_cookie(
        port, path, "", bob,
      )
      assert_eq(no_token.code, 403)
      let (accepted, _) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{csrf}&role=owner",
        bob,
      )
      assert_eq(accepted.code, 303)
      assert_eq(
        accepted.headers.get("location"),
        Some("/\{invitation.team_name_key}?tab=members"),
      )
      let (replay, _) = @http_test.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{csrf}",
        bob,
      )
      assert_eq(replay.code, 404)
    }
    let (teams, body) = @http_test.http_get_path_with_cookie(
      port, "/-/teams", bob,
    )
    assert_eq(teams.code, 200)
    assert_true(!body.contains("Pending invitations"))
    for handle in ["squad", "studio", "workshop"] {
      assert_true(body.contains("href=\"/\{handle}\""))
    }
    assert_eq(
      @identity.list_teams(pool, recipient).map(team => {
        (team.name_key, team.role)
      }),
      [
        ("squad", Some("owner")),
        ("studio", Some("member")),
        ("workshop", Some("admin")),
      ],
    )
    let credentials : String = @db_test.bob_password_hash(pool)
    assert_eq(credentials, "test")
  })
}
