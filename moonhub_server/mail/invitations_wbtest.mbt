///|
async test "deleted invitations never deliver orphaned invitation credentials" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    pool.with_client(client => ignore(@db_test.set_bob_email(client)))
    let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
    pool.with_client(client => {
      let _ = @db_test.delete_invitation(client, id)
      assert_true(@db_test.has_unlinked_mail(client))
      let _ = @db_test.enqueue_plain_mail(client)
    })
    let message = claim_next_email(pool, "worker").unwrap()
    assert_eq(message.subject, "Plain email")
    mark_email_delivered(pool, message, "test-provider")
    assert_true(claim_next_email(pool, "worker") is None)
  })
}

///|
async test "mail claims exclude in-flight deliveries and recover stale claims" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    pool.with_client(client => ignore(@db_test.set_bob_email(client)))
    let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
    let message = claim_next_email(pool, "first-worker").unwrap()
    assert_true(claim_next_email(pool, "second-worker") is None)
    pool.with_client(client => {
      let _ = @db_test.mark_invitation_mail_failed(client, id)
    })
    try @identity.resend_invitation_email(pool, actor, team.id, id) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("reset an in-flight email delivery")
    }
    pool.with_client(client => {
      let _ = @db_test.expire_mail_claim(client, message.id)
    })
    assert_eq(claim_next_email(pool, "second-worker").unwrap().id, message.id)
  })
}

///|
async test "only the current email claim can complete or reschedule delivery" {
  @db_test.with_ssh_test_db(pool => {
    pool.with_client(c => ignore(@db_test.enqueue_fixture_mail(c)))
    let original = claim_next_email(pool, "worker").unwrap()
    pool.with_client(c => ignore(@db_test.expire_mail_claim(c, original.id)))
    let current = claim_next_email(pool, "worker").unwrap()
    assert_eq(current.id, original.id)
    mark_email_delivered(pool, original, "expired-attempt")
    mark_email_failed(pool, original, "expired-attempt")
    pool.with_client(c => {
      let row = @db_test.mail_claim(c, current.id)
      assert_eq((row.status : String), "pending")
      assert_eq((row.locked_by : String), current.claim)
      assert_eq((row.attempt_count : Int64), 2L)
      assert_true((row.last_error : String?) is None)
    })
    mark_email_delivered(pool, current, "current-attempt")
    mark_email_failed(pool, original, "expired-attempt")
    pool.with_client(c => {
      let row = @db_test.delivered_mail(c, current.id)
      assert_eq((row.status : String), "sent")
      assert_eq((row.provider_message_id : String), "current-attempt")
    })
    assert_true(claim_next_email(pool, "another-worker") is None)
  })
}
