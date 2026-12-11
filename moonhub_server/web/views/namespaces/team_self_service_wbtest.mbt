///|
async test "a regular user can create a team and invite an existing account" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, bob, _) => {
    let (new_team, body) = @web_testkit.http_get_path_with_cookie(
      port, "/-/teams/new", alice,
    )
    assert_eq(new_team.code, 200)
    assert_true(body.contains("Create team"))
    let (reserved, _) = @web_testkit.http_post_path_with_cookie(
      port, "/-/teams", "name_key=admin&display_name=Reserved", alice,
    )
    assert_eq(reserved.code, 400)
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port, "/-/teams", "name_key=studio&display_name=Studio", alice,
    )
    assert_eq(created.code, 303)
    assert_eq(created.headers.get("location"), Some("/studio"))
    let (team, body) = @web_testkit.http_get_path_with_cookie(
      port, "/studio?tab=members", alice,
    )
    assert_eq(team.code, 200)
    assert_true(body.contains(">owner<"))
    assert_true(body.contains("Invite member"))
    let (username_invite, _) = @web_testkit.http_post_path_with_cookie(
      port, "/studio/-/invitations", "email=bob", alice,
    )
    assert_eq(username_invite.code, 303)
    assert_true(@mail.claim_next_email(pool, "team-test") is None)
    let (_, bob_teams) = @web_testkit.http_get_path_with_cookie(
      port, "/-/teams", bob,
    )
    assert_true(bob_teams.contains("Pending invitations"))
    assert_true(bob_teams.contains("<strong>Studio</strong>"))
    let (unknown, body) = @web_testkit.http_post_path_with_cookie(
      port, "/studio/-/invitations", "email=guest%40example.com", alice,
    )
    assert_eq(unknown.code, 400)
    assert_true(body.contains("No active account"))
  })
}

///|
async test "a registered user accepts invitations to multiple teams with the same account" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, bob, _) => {
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE \"user\" SET email = 'bob@example.com' WHERE id = 2",
        ),
      )
    })
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port, "/-/teams", "name_key=studio&display_name=Studio", alice,
    )
    assert_eq(created.code, 303)
    for (team, role) in [("studio", "member"), ("workshop", "admin")] {
      let (sent, body) = @web_testkit.http_post_path_with_cookie(
        port,
        "/\{team}/-/invitations",
        "email=BOB%40example.com&role=\{role}",
        alice,
      )
      assert_eq(sent.code, 303, msg=body)
    }
    let (duplicate, _) = @web_testkit.http_post_path_with_cookie(
      port, "/studio/-/invitations", "email=bob%40example.com", alice,
    )
    assert_eq(duplicate.code, 400)
    for _ in 0..<2 {
      let mail = @mail.claim_next_email(pool, "team-test").unwrap()
      assert_eq(mail.to_email, "bob@example.com")
      assert_true(!mail.body.contains("One-time password"))
      @mail.mark_email_delivered(pool, mail, "test-provider")
    }
    let (before, _) = @web_testkit.http_get_path_with_cookie(
      port, "/studio", bob,
    )
    assert_eq(before.code, 403)
    let (inbox, body) = @web_testkit.http_get_path_with_cookie(
      port, "/-/teams", bob,
    )
    assert_eq(inbox.code, 200)
    assert_true(body.contains("Pending invitations"))
    assert_true(body.contains("href=\"/squad\""))
    assert_true(!body.contains("href=\"/studio\""))
    let csrf = @web_testkit.extract_attr(
      body, "name=\"csrf_token\"", "value=\"",
    )
    let recipient = @identity.active_user_by_name(pool, "bob")
    let pending = @identity.pending_team_invitations(pool, recipient)
    assert_eq(pending.length(), 2)
    for invitation in pending {
      let path = "/-/teams/invitations/\{invitation.id}/accept"
      let other_token = @web_context.form_csrf_token(
        alice.value,
        "accept-team-invitation",
      )
      let (wrong_account, _) = @web_testkit.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{other_token}",
        alice,
      )
      assert_eq(wrong_account.code, 404)
      let (no_token, _) = @web_testkit.http_post_path_with_cookie(
        port, path, "", bob,
      )
      assert_eq(no_token.code, 403)
      let (accepted, _) = @web_testkit.http_post_path_with_cookie(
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
      let (replay, _) = @web_testkit.http_post_path_with_cookie(
        port,
        path,
        "csrf_token=\{csrf}",
        bob,
      )
      assert_eq(replay.code, 404)
    }
    let (teams, body) = @web_testkit.http_get_path_with_cookie(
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
    pool.with_client(client => {
      let credentials : String = client
        .query_one("SELECT password_hash FROM \"user\" WHERE id = 2")
        .get_name("password_hash")
      assert_eq(credentials, "test")
    })
  })
}
