///|
async test "deleted invitations never deliver orphaned invitation credentials" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    ignore(@db_test.set_bob_email(pool))
    let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
    {
      let _ = @db_test.delete_invitation(pool, id)
      assert_true(@db_test.has_unlinked_mail(pool))
      let _ = @db_test.enqueue_plain_mail(pool)
    }
    let message = claim_next_email(pool, "worker").unwrap()
    assert_eq(message.subject, "Plain email")
    assert_invalidated(@db_test.invitation_mail(pool, None))
    mark_email_delivered(pool, message, "test-provider")
    assert_true(claim_next_email(pool, "worker") is None)
  })
}

///|
async test "mail claims exclude in-flight deliveries and recover stale claims" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    ignore(@db_test.set_bob_email(pool))
    let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
    let message = claim_next_email(pool, "first-worker").unwrap()
    assert_true(claim_next_email(pool, "second-worker") is None)
    {
      let _ = @db_test.mark_invitation_mail_failed(pool, id)
    }
    try @identity.resend_invitation_email(pool, actor, team.id, id) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("reset an in-flight email delivery")
    }
    {
      let _ = @db_test.expire_mail_claim(pool, message.id)
    }
    assert_eq(claim_next_email(pool, "second-worker").unwrap().id, message.id)
  })
}

///|
async test "only the current email claim can complete or reschedule delivery" {
  @db_test.with_ssh_test_db(pool => {
    ignore(@db_test.enqueue_fixture_mail(pool))
    let original = claim_next_email(pool, "worker").unwrap()
    ignore(@db_test.expire_mail_claim(pool, original.id))
    let current = claim_next_email(pool, "worker").unwrap()
    assert_eq(current.id, original.id)
    mark_email_delivered(pool, original, "expired-attempt")
    mark_email_failed(pool, original, "expired-attempt")
    {
      let row = @db_test.mail_claim(pool, current.id)
      assert_eq((row.status : String), "pending")
      assert_eq((row.locked_by : String), current.claim)
      assert_eq((row.attempt_count : Int64), 2L)
      assert_true((row.last_error : String?) is None)
    }
    mark_email_delivered(pool, current, "current-attempt")
    mark_email_failed(pool, original, "expired-attempt")
    {
      let row = @db_test.delivered_mail(pool, current.id)
      assert_eq((row.status : String), "sent")
      assert_eq((row.provider_message_id : String), "current-attempt")
    }
    assert_true(claim_next_email(pool, "another-worker") is None)
  })
}

///|
fn assert_invalidated(mail : @db_test.InvitationMailRow) -> Unit raise {
  assert_eq(mail.status, "failed")
  assert_eq(mail.body, "Invitation is no longer valid.")
  assert_eq(mail.last_error, Some("Invitation is no longer valid."))
  assert_true(mail.locked_at is None)
  assert_true(mail.locked_by is None)
}

///|
async test "invitation transitions invalidate pending mail before any worker runs" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    ignore(@db_test.set_bob_email(pool))
    let first = @identity.invite_team_member(pool, actor, team, "bob", "member")
    ignore(@db_test.expire_team_invitation(pool, first))
    let second = @identity.invite_team_member(
      pool, actor, team, "bob", "member",
    )
    assert_invalidated(@db_test.invitation_mail(pool, Some(first)))
    assert_true(@identity.revoke_invitation(pool, actor, team.id, second))
    assert_invalidated(@db_test.invitation_mail(pool, Some(second)))
    let third = @identity.invite_team_member(pool, actor, team, "bob", "member")
    assert_eq(@identity.accept_team_invitation(pool, bob, third), "workshop")
    assert_invalidated(@db_test.invitation_mail(pool, Some(third)))
  })
}

///|
async test "expired invitation cleanup is bounded and repeatable" {
  @db_test.with_ssh_test_db(pool => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let id = pool.with_transaction(tx => {
      let id = @db_test.seed_invitation_credentials(tx, "test").id
      for _ in 0..<33 {
        ignore(@db_test.seed_invitation_mail(tx, id, "secret"))
      }
      id
    })
    assert_eq(pool.with_transaction(@queries.sweep_invalid_invitations), 0)
    assert_eq(
      @identity.invitation_credentials(pool, admin, 3L, id).body,
      "secret",
    )
    ignore(@db_test.expire_team_invitation(pool, id))
    for count in [32, 1, 0] {
      assert_eq(
        pool.with_transaction(@queries.sweep_invalid_invitations),
        count,
      )
    }
    assert_true(claim_next_email(pool, "worker") is None)
  })
}

///|
async test "a racing revocation prevents claims and resends before cleanup" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    ignore(@db_test.set_bob_email(pool))
    let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
    ignore(@db_test.mark_invitation_mail_failed(pool, id))
    pool.with_transaction(tx => {
      assert_eq(@db_test.revoke_invitation_in_progress(tx, id), 1)
      @async.with_timeout(4000, () => {
        assert_true(claim_next_email(pool, "worker") is None)
        assert_eq(@queries.resend_invitation(pool, id, team.id), 0)
      })
    })
    assert_true(claim_next_email(pool, "worker") is None)
    assert_invalidated(@db_test.invitation_mail(pool, Some(id)))
    assert_eq(@queries.resend_invitation(pool, id, team.id), 0)
  })
}

///|
async test "revocation respects current invitation receipts and fences stale workers" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "workshop").unwrap()
    ignore(@db_test.set_bob_email(pool))
    for expired in [false, true] {
      let id = @identity.invite_team_member(pool, actor, team, "bob", "member")
      let message = claim_next_email(pool, "worker").unwrap()
      assert_true(@identity.revoke_invitation(pool, actor, team.id, id))
      assert_true(claim_next_email(pool, "other") is None)
      assert_eq(@db_test.mail_claim(pool, message.id).locked_by, message.claim)
      if expired {
        ignore(@db_test.expire_mail_claim(pool, message.id))
        assert_true(claim_next_email(pool, "other") is None)
      }
      mark_email_delivered(pool, message, "provider")
      mark_email_failed(pool, message, "failure")
      let row = @db_test.invitation_mail(pool, Some(id))
      if expired {
        assert_invalidated(row)
      } else {
        assert_eq(row.status, "sent")
      }
    }
  })
}
