///|
async test "rerun environment membership preserves adjacent high run numbers" {
  @db_test.with_ssh_test_db(pool => {
    @db_test.seed_versioned_merge(pool, "a".repeat(40))
    let actor = @identity.active_user_by_name(pool, "alice")
    let runtime = test_services(pool).runtime
    let changes = numbers => {
      runtime.rerun_environment_changes(actor, protocol_repo, numbers)
    }
    assert_true(changes([]).is_empty())
    for value in [9007199254740993L, 9223372036854775807L] {
      assert_eq(
        @db_test.seed_completed_merge_run(
          pool,
          value,
          @workflow.format_version.to_int64(),
        ),
        1,
      )
      let number = @runtime.RunNumber::new(value)
      let adjacent = @runtime.RunNumber::new(value - 1L)
      assert_true(changes([adjacent]).is_empty())
      let page = changes([adjacent, number, number])
      assert_eq(page.length(), 1)
      assert_true(page[number] is Unchanged)
    }
  })
}

///|
async test "attempt expiration skips a locked repository until its scheduling lock is available" {
  with_protocol_fixture((coordinator, pool, _, _, _, clock) => {
    ignore(coordinator.runtime.claim(provider_secret, claim_request()).unwrap())
    clock.val += @protocol.lease_ms
    pool.with_transaction(tx => {
      tx.lock(Schedule(1L))
      assert_eq(coordinator.runtime.expire_attempts(), 0)
    })
    assert_eq(coordinator.runtime.expire_attempts(), 1)
    assert_eq(coordinator.runtime.expire_attempts(), 0)
  })
}
