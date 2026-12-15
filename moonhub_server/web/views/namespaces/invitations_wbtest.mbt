///|
async test "team invitations require an active account and deduplicate username and email" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, _, _) => {
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE \"user\" SET email = 'bob@example.com' WHERE id = 2",
        ),
      )
      ignore(
        client.execute("UPDATE \"user\" SET status = 'disabled' WHERE id = 3"),
      )
    })
    let path = "/workshop/-/invitations"
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port, path, "email=bob", alice,
    )
    assert_eq(created.code, 303)
    for
      (form, message) in [
        ("email=BOB%40example.com", "already has a pending invitation"),
        ("email=admin", "No active account"),
        ("email=guest%40example.com", "No active account"),
      ] {
      let (response, body) = @web_testkit.http_post_path_with_cookie(
        port, path, form, alice,
      )
      assert_eq(response.code, 400)
      assert_true(body.contains(message))
      assert_true(!body.contains("sql="))
    }
    pool.with_client(client => {
      assert_eq(client.query_all("SELECT id FROM invitation").length(), 1)
      assert_eq(client.query_all("SELECT id FROM email_outbox").length(), 1)
    })
  })
}

///|
async test "invalid invitation submissions never disclose a team's membership to outsiders" {
  @web_testkit.with_ssh_settings_app((port, pool, _, bob, _) => {
    pool.with_client(client => {
      let _ = client.execute(
        "UPDATE \"user\" SET email = 'private-member@example.com' WHERE id = 1",
      )
    })
    for
      form in [
        "", "email=invalid&name_key=guest&display_name=Guest", "email=guest@example.com&name_key=guest&display_name=Guest",
      ] {
      let (response, body) = @web_testkit.http_post_path_with_cookie(
        port, "/workshop/-/invitations", form, bob,
      )
      assert_eq(response.code, 403)
      assert_true(!body.contains("private-member@example.com"))
      assert_true(!body.contains("Invite member"))
    }
    pool.with_client(client => {
      assert_true(client.query_all("SELECT id FROM invitation").is_empty())
    })
  })
}

///|
async test "expired accepted and revoked invitation emails cannot be resent or delivered" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE \"user\" SET email = 'bob@example.com' WHERE id = 2",
        ),
      )
    })
    for state in ["expired", "accepted", "revoked"] {
      let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
      pool.with_client(client => {
        let _ = if state == "expired" {
          client.execute(
            "UPDATE invitation SET expires_at = datetime('now', '-1 second') WHERE id = ?",
            params=[id],
          )
        } else {
          client.execute("UPDATE invitation SET status = ? WHERE id = ?", params=[
            state, id,
          ])
        }
        let _ = client.execute(
          "UPDATE email_outbox SET last_error = 'prior failure' WHERE invitation_id = ?",
          params=[id],
        )
      })
      let (response, _) = @web_testkit.http_post_path_with_cookie(
        port,
        "/workshop/-/invitations/\{id}/resend",
        "",
        alice,
      )
      assert_eq(response.code, 404)
    }
    assert_true(@mail.claim_next_email(pool, "worker") is None)
  })
}

///|
async test "mail diagnostics remain private even on administrator invitation pages" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, _, admin) => {
    let actor = @identity.active_user_by_name(pool, "admin")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    let id = seed_legacy_invitation_credentials(pool)
    let message = @mail.claim_next_email(pool, "worker").unwrap()
    @mail.mark_email_failed(
      pool, message, @web_testkit.private_error_test_detail,
    )
    for cookie in [alice, admin] {
      let (response, body) = @web_testkit.http_get_path_with_cookie(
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
    let (response, body) = @web_testkit.http_post_path_with_cookie(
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
      Some(@web_testkit.private_error_test_detail),
    )
  })
}

///|
async test "invitation queue failures roll back creation and expose only a generic error" {
  @web_testkit.with_ssh_settings_app((port, pool, alice, _, _) => {
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE \"user\" SET email = 'bob@example.com' WHERE id = 2",
        ),
      )
      client.batch_execute(
        "ALTER TABLE email_outbox ADD CONSTRAINT \"private-diagnostic-sentinel\" CHECK (false) NOT VALID",
      )
    })
    let (response, body) = @web_testkit.http_post_path_with_cookie(
      port, "/workshop/-/invitations", "email=bob", alice,
    )
    assert_eq(response.code, 500)
    assert_true(body.contains(@domain.internal_error_message))
    assert_true(!body.contains("private-diagnostic-sentinel"))
    assert_true(!body.contains("INSERT INTO"))
    pool.with_client(client => {
      assert_true(client.query_all("SELECT id FROM invitation").is_empty())
      assert_true(client.query_all("SELECT id FROM email_outbox").is_empty())
      client.batch_execute(
        "ALTER TABLE email_outbox DROP CONSTRAINT \"private-diagnostic-sentinel\"",
      )
    })
    let (response, _) = @web_testkit.http_post_path_with_cookie(
      port, "/workshop/-/invitations", "email=bob", alice,
    )
    assert_eq(response.code, 303)
  })
}
