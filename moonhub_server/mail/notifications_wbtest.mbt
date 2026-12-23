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
      assert_eq(queued.attempt_count, 0L)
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

///|
async test "PostgreSQL notification claims reject revocations after the cleanup sweep" {
  for
    revoked in [
      "visibility", "account", "address", "preference", "subscription",
    ] {
    @db_test.with_ssh_test_db(pool => {
      @db_test.enable_admin_notifications(pool)
      if revoked == "visibility" {
        ignore(@db_test.make_repository_public(pool))
        ignore(@db_test.invalidate_admin(pool, "demote_admin"))
      }
      @async.with_task_group(group => {
        let worker = pool.with_transaction(tx => {
          @db_test.hold_notification_selection(
            tx,
            make_private=revoked == "visibility",
          )
          let worker = group.spawn(() => claim_next_email(pool, "worker"))
          @async.with_timeout(4000, () => {
            while @db_test.blocked_writers(tx) == 0L {
              @async.pause()
            }
          })
          match revoked {
            "visibility" => ()
            "account" => ignore(@db_test.disable_site_admin(pool))
            _ => ignore(@db_test.revoke_notification_access(pool, revoked))
          }
          worker
        })
        assert_true(worker.wait() is None, msg=revoked)
      })
      let mail = @db_test.notification_mail(pool)
      assert_eq(mail.status, "failed")
      assert_eq(
        mail.body,
        "Collaboration notification is no longer deliverable.",
      )
      assert_true(mail.locked_by is None)
      assert_eq(mail.attempt_count, 0L)
    })
  }
}

///|
async test "PostgreSQL concurrent mail workers share one notification attempt" {
  @db_test.with_ssh_test_db(pool => {
    @db_test.enable_admin_notifications(pool)
    @async.with_task_group(group => {
      let workers = pool.with_transaction(tx => {
        @db_test.hold_notification_selection(tx)
        let workers = [
          for _ in 0..<2 => group.spawn(() => claim_next_email(pool, "worker"))
        ]
        @async.with_timeout(4000, () => {
          while @db_test.blocked_writers(tx) < 2L {
            @async.pause()
          }
        })
        workers
      })
      let first = workers[0].wait()
      let second = workers[1].wait()
      assert_true((first is None) != (second is None))
      let mail = @db_test.notification_mail(pool)
      assert_eq(mail.attempt_count, 1L)
      assert_true(mail.locked_by is Some(_))
    })
  })
}
