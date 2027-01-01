///|
async test "team invitations require an active account and deduplicate username and email" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    {
      ignore(@db_test.set_bob_address(pool))
      @db_test.set_user_status(pool, @db_test.admin_id, "disabled")
    }
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let csrf = @web_context.form_csrf_token(
      alice.value,
      "team-invite:\{workshop.id}",
    )
    let path = "/workshop/-/invitations"
    let (created, _) = @http_test.http_post_path_with_cookie(
      port,
      path,
      "csrf_token=\{csrf}&email=bob",
      alice,
    )
    assert_eq(created.code, 303)
    for
      (form, message) in [
        (
          "csrf_token=\{csrf}&email=BOB%40example.com",
          "already has a pending invitation",
        ),
        ("csrf_token=\{csrf}&email=admin", "No active account"),
        ("csrf_token=\{csrf}&email=guest%40example.com", "No active account"),
      ] {
      let (response, body) = @http_test.http_post_path_with_cookie(
        port, path, form, alice,
      )
      assert_eq(response.code, 400)
      assert_true(body.contains(message))
      assert_true(!body.contains("sql="))
    }
    assert_eq(@db_test.invitation_count(pool), 1)
    assert_eq(@db_test.outbox_count(pool), 1)
  })
}

///|
async test "invalid invitation submissions never disclose a team's membership to outsiders" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let bob = sessions.bob
    {
      let _ = @db_test.set_private_member_email(pool)
    }
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let bob_csrf = @web_context.form_csrf_token(
      bob.value,
      "team-invite:\{workshop.id}",
    )
    for
      form in [
        "csrf_token=\{bob_csrf}",
        "csrf_token=\{bob_csrf}&email=invalid&name_key=guest&display_name=Guest",
        "csrf_token=\{bob_csrf}&email=guest@example.com&name_key=guest&display_name=Guest",
      ] {
      let (response, body) = @http_test.http_post_path_with_cookie(
        port, "/workshop/-/invitations", form, bob,
      )
      assert_eq(response.code, 403)
      assert_true(!body.contains("private-member@example.com"))
      assert_true(!body.contains("Invite member"))
    }
    assert_true(@db_test.invitation_count(pool) == 0)
  })
}

///|
async test "expired accepted and revoked invitation emails cannot be resent or delivered" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    ignore(@db_test.set_bob_address(pool))
    for state in ["expired", "accepted", "revoked"] {
      let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
      {
        let _ = if state == "expired" {
          @db_test.expire_team_invitation(pool, id)
        } else {
          @db_test.set_invitation_status(pool, state, id)
        }
        let _ = @db_test.set_previous_delivery_error(pool, id)
      }
      let resend_csrf = @web_context.form_csrf_token(
        alice.value,
        "team-invitation-resend:\{team.id}",
      )
      let (response, _) = @http_test.http_post_path_with_cookie(
        port,
        "/workshop/-/invitations/\{id}/resend",
        "csrf_token=\{resend_csrf}",
        alice,
      )
      assert_eq(response.code, 404)
    }
    assert_true(@mail.claim_next_email(pool, "worker") is None)
  })
}

///|
async test "mail diagnostics remain private even on administrator invitation pages" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let admin = sessions.admin
    let actor = @identity.active_user_by_name(pool, "admin")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let id = @web_testkit.seed_legacy_invitation_credentials(pool)
    let message = @mail.claim_next_email(pool, "worker").unwrap()
    @mail.mark_email_failed(pool, message, @http_test.private_error_test_detail)
    for cookie in [alice, admin] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, "/workshop", cookie,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains(@domain.email_delivery_error_message))
      assert_true(!body.contains("private-diagnostic-sentinel"))
    }
    let token = @web_context.form_csrf_token(
      admin.value,
      "invitation-credentials:3",
    )
    let (response, body) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations/\{id}/credentials",
      "csrf_token=\{token}",
      admin,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains(@domain.email_delivery_error_message))
    assert_true(!body.contains("private-diagnostic-sentinel"))
    assert_eq(
      @identity.invitation_credentials(pool, actor, team.id, id).email_last_error,
      Some(@http_test.private_error_test_detail),
    )
  })
}

///|
async test "invitation queue failures roll back creation and expose only a generic error" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    {
      ignore(@db_test.set_bob_address(pool))
      @db_test.reject_invitation_mail(pool)
    }
    let workshop = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let csrf = @web_context.form_csrf_token(
      alice.value,
      "team-invite:\{workshop.id}",
    )
    let (response, body) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations",
      "csrf_token=\{csrf}&email=bob",
      alice,
    )
    assert_eq(response.code, 500)
    assert_true(body.contains(@domain.internal_error_message))
    assert_true(!body.contains("private-diagnostic-sentinel"))
    assert_true(!body.contains("INSERT INTO"))
    {
      assert_true(@db_test.invitation_count(pool) == 0)
      assert_true(@db_test.outbox_count(pool) == 0)
      @db_test.allow_invitation_mail(pool)
    }
    let (response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/workshop/-/invitations",
      "csrf_token=\{csrf}&email=bob",
      alice,
    )
    assert_eq(response.code, 303)
  })
}
