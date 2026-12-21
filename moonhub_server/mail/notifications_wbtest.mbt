///|
async test "collaboration email rechecks permissions preferences addresses and subscriptions" {
  @db_test.with_ssh_test_db(pool => {
    @db_test.enable_admin_notifications(pool)
    let first = claim_next_email(pool, "worker").unwrap()
    assert_eq(first.to_email, "admin@example.com")
    assert_true(first.body.contains("/alice/demo/issues/1"))
    assert_true(!first.body.contains("Secret reply"))
    mark_email_delivered(pool, first, "test")
    for revoked in ["preference", "subscription", "address", "permission"] {
      {
        @db_test.restore_admin_notifications(pool)
        ignore(@db_test.revoke_notification_access(pool, revoked))
      }
      assert_true(claim_next_email(pool, "worker") is None, msg=revoked)
    }
  })
}

///|
async test "transfer pauses collaboration emails, blocks active sends, and retargets queued links" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    {
      @db_test.configure_notification_recipient(pool)
      @db_test.begin_demo_transfer(pool)
      assert_true(claim_next_email(pool, "worker") is None)
      let queued = @db_test.notification_mail(pool)
      assert_eq((queued.status : String), "pending")
      assert_true((queued.body : String).contains("/alice/demo/issues/1"))
      assert_true((queued.locked_by : String?) is None)
      @db_test.finish_demo_transfer(pool)
    }
    let active = claim_next_email(pool, "worker").unwrap()
    try
      @repository.transfer_repository(
        pool,
        root,
        alice,
        { owner: "alice", name: "demo", },
        1L,
        3L,
        "alice/demo",
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("collaboration email is being sent"))
      err => raise err
    } noraise {
      _ => fail("transfer started while a collaboration email was being sent")
    }
    mark_email_failed(pool, active, "test lease release")
    let target = @repository.transfer_repository(
      pool,
      root,
      alice,
      { owner: "alice", name: "demo", },
      1L,
      3L,
      "alice/demo",
    )
    assert_eq(target.path(), "workshop/demo")
    ignore(@db_test.retry_notification_mail(pool))
    let moved = claim_next_email(pool, "worker").unwrap()
    assert_true(moved.body.contains("/workshop/demo/issues/1"))
    assert_false(moved.body.contains("/alice/demo/issues/1"))
  })
}
