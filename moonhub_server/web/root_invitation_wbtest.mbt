///|
async test "root invitation creates team and revoked membership invitations cannot be accepted" {
  with_production_test_app(async fn(_app, port, pool) {
    let root_invitation_cookie = @http_test.login_test_user(
      port, test_auth_name_key, test_auth_password,
    )
    let (change_response, _) = @http_test.http_post_path_with_cookie(
      port, "/-/change-password", "new_password=changedPassword123&confirm_password=changedPassword123",
      root_invitation_cookie,
    )
    assert_eq(change_response.code, 303)

    let root_cookie = @http_test.login_test_user(
      port, test_auth_name_key, "changedPassword123",
    )
    let (teams_response, teams_body) = @http_test.http_get_path_with_cookie(
      port, "/-/orgs", root_cookie,
    )
    assert_eq(teams_response.code, 200)
    assert_true(teams_body.contains("New organization"))

    let create_csrf = @web_context.form_csrf_token(
      root_cookie.value,
      "team-create",
    )
    let (create_response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/orgs",
      "csrf_token=\{create_csrf}&name_key=moonhub_test_team&display_name=Moonhub%20Test%20Team",
      root_cookie,
    )
    assert_eq(create_response.code, 303)
    assert_true(
      create_response.headers.get("location") is Some("/moonhub_test_team"),
    )
    let created_team = @identity.get_team_by_name_key(pool, "moonhub_test_team").unwrap()

    let invitee_password = "ExistingAccountPassword123"
    ignore(
      @db_test.seed_namespace_user(
        pool,
        @identity.hash_password(invitee_password),
      ),
    )
    let invite_csrf = @web_context.form_csrf_token(
      root_cookie.value,
      "team-invite:\{created_team.id}",
    )
    let invite_body = "csrf_token=\{invite_csrf}&email=invited-admin%40example.com&role=admin"
    let (invite_response, _) = @http_test.http_post_path_with_cookie(
      port, "/moonhub_test_team/-/invitations", invite_body, root_cookie,
    )
    assert_eq(invite_response.code, 303)
    let (pending_page_response, pending_page_body) = @http_test.http_get_path_with_cookie(
      port, "/moonhub_test_team", root_cookie,
    )
    assert_eq(pending_page_response.code, 200)
    assert_true(pending_page_body.contains("<th>Delivery</th>"))
    assert_true(pending_page_body.contains("data-delivery=\"pending\">Queued"))
    assert_true(pending_page_body.contains("Awaiting acceptance"))
    let outbox_id = @web_testkit.latest_invited_admin_outbox_id(pool)
    assert_true(
      @mail.deliver_next_email(
        pool,
        "test-worker",
        @mail.File(outbox_dir=@test_support.test_mail_outbox_dir),
      ),
    )
    let outbox_row = @db_test.invitation_delivery(pool, outbox_id)
    assert_eq((outbox_row.status : String), "sent")
    assert_eq((outbox_row.provider_message_id : String), "file-\{outbox_id}")
    let mail_text = @fs.read_file(
      "\{@test_support.test_mail_outbox_dir}/\{outbox_id}.eml",
    ).text()
    assert_true(mail_text.contains("To: invited-admin@example.com"))
    assert_true(!mail_text.contains("One-time password:"))
    let invitation_row = @db_test.admin_invitation(pool)
    let invitation_id : Int64 = invitation_row.id
    assert_eq((invitation_row.status : String), "sent")
    assert_eq((outbox_row.invitation_id : Int64), invitation_id)
    {
      let _ = @db_test.fail_invitation_delivery(pool, outbox_id)
    }
    let (_, failed_page_body) = @http_test.http_get_path_with_cookie(
      port, "/moonhub_test_team", root_cookie,
    )
    assert_true(failed_page_body.contains(">Resend</button>"))
    let resend_csrf = @web_context.form_csrf_token(
      root_cookie.value,
      "team-invitation-resend:\{created_team.id}",
    )
    let (resend_response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/moonhub_test_team/-/invitations/\{invitation_id.to_string()}/resend",
      "csrf_token=\{resend_csrf}",
      root_cookie,
    )
    assert_eq(resend_response.code, 303)
    let resent_row = @db_test.invitation_retry_state(pool, outbox_id)
    assert_eq((resent_row.status : String), "pending")
    assert_eq((resent_row.attempt_count : Int64), 0L)
    assert_true((resent_row.last_error : String?) is None)
    assert_true((resent_row.provider_message_id : String?) is None)
    assert_true((resent_row.sent_at : String?) is None)
    assert_true(
      @mail.deliver_next_email(
        pool,
        "test-worker",
        @mail.File(outbox_dir=@test_support.test_mail_outbox_dir),
      ),
    )
    let (sent_page_response, sent_page_body) = @http_test.http_get_path_with_cookie(
      port, "/moonhub_test_team", root_cookie,
    )
    assert_eq(sent_page_response.code, 200)
    assert_true(sent_page_body.contains("data-delivery=\"sent\">Delivered"))

    let revoke_csrf = @web_context.form_csrf_token(
      root_cookie.value,
      "team-invitation-revoke:\{created_team.id}",
    )
    let (revoke_response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/moonhub_test_team/-/invitations/\{invitation_id.to_string()}/revoke",
      "csrf_token=\{revoke_csrf}",
      root_cookie,
    )
    assert_eq(revoke_response.code, 303)
    let revoked_row = @db_test.invitation_status(pool, invitation_id)
    assert_eq((revoked_row.status : String), "revoked")

    let invitee = @http_test.login_test_user(
      port, "moonhub_invited_admin", invitee_password,
    )
    let token = @web_context.form_csrf_token(
      invitee.value,
      "accept-team-invitation",
    )
    let (denied, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/orgs/invitations/\{invitation_id}/accept",
      "csrf_token=\{token}",
      invitee,
    )
    assert_eq(denied.code, 404)
  })
}
