///|
async fn record_comparison_test_push(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  branch : String,
  old : String,
  new : String,
  confirmation~ : String = "committed",
  workflow_events~ : Bool = false,
  key~ : String = @identity.random_hex(16),
  git_dir? : String,
) -> Unit {
  let updates = "\{old} \{new} refs/heads/\{branch}\n"
  @repository.record_received_transaction(
    pool,
    actor,
    scope.repo,
    key,
    "prepared",
    updates,
    workflow_events~,
  )
  if !confirmation.is_empty() {
    @repository.record_received_transaction(
      pool,
      actor,
      scope.repo,
      key,
      confirmation,
      updates,
      git_dir?,
      workflow_events~,
    )
  }
}

///|
async test "comparison worker coalesces a push burst without publishing or consuming a stale result" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let first = @test_support.merge_test_commit(dir, "feature", base, "one\n")
    let mr = create_merge_request(
      pool, scope, dir, alice, "Ready", "", "feature", "master", false,
    )
    assert_true(
      merge_readiness(pool, scope, mr, None)
      is Waiting(code="comparison_pending", ..),
    )
    let a = @test_support.merge_test_commit(dir, "feature", first, "A\n")
    record_comparison_test_push(pool, scope, alice, "feature", first, a)
    let captured = {
      let lock = @repository.repository_write_lock(root, repo)
      defer lock.close()
      capture_comparisons(pool, scope, dir)
    }
    assert_eq(captured.length(), 1)
    assert_eq(captured[0].source_sha, a)
    let comparing = @async.Semaphore(1, initial_value=0)
    let continue_comparison = @async.Semaphore(1, initial_value=0)
    let c = @async.with_task_group(group => {
      let comparison = group.spawn(() => {
        guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
          fail("comparison work lock was busy")
        }
        defer work.close()
        comparing.release()
        continue_comparison.acquire()
        let (state, revision) = compare_input(dir, captured[0])
        assert_true(revision is Some(_))
        let lock = @repository.repository_write_lock(root, repo)
        defer lock.close()
        publish_comparisons(
          pool,
          scope,
          dir,
          [(captured[0], state, revision)],
          (_, _) => (),
        )
      })
      comparing.acquire()
      let c = {
        let lock = @repository.repository_write_lock(root, repo)
        defer lock.close()
        let b = @test_support.merge_test_commit(dir, "feature", a, "B\n")
        record_comparison_test_push(pool, scope, alice, "feature", a, b)
        let c = @test_support.merge_test_commit(dir, "feature", b, "C\n")
        record_comparison_test_push(pool, scope, alice, "feature", b, c)
        c
      }
      assert_false(
        refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
          ()
        }),
      )
      continue_comparison.release()
      comparison.wait()
      c
    })
    let pending = require_merge_request(pool, scope, mr.number)
    assert_eq(pending.range_activity_id, 1L)
    assert_eq(pending.comparison_requested, 3L)
    assert_eq(pending.comparison_processed, 0L)
    assert_eq(merge_comparison_status(pending), "pending")
    assert_true(
      merge_readiness(pool, scope, pending, Some(current_comparison(pending)))
      is Waiting(code="comparison_pending", ..),
    )
    assert_true(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    let latest = require_merge_request(pool, scope, mr.number)
    let history = list_merge_activity(pool, latest, 1L)
    assert_eq(history.map(item => item.kind), [
      "updated", "source_push", "source_push", "source_push", "opened",
    ])
    assert_eq(latest.range_activity_id, history[0].id)
    assert_eq(latest.comparison_processed, 3L)
    assert_eq(current_comparison(latest).source_sha, c)
    assert_eq(
      comparison_for_activity(pool, latest, version=1L).source_sha,
      first,
    )
    assert_true(merge_checks(pool, latest).is_empty())
    assert_false(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
  })
}

///|
async test "comparison worker recovers temporary pins and preserves saved versions across branch deletion" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let first = @test_support.merge_test_commit(dir, "feature", base, "one\n")
    let mr = create_merge_request(
      pool, scope, dir, alice, "Ready", "", "feature", "master", false,
    )
    let second = @test_support.merge_test_commit(dir, "feature", first, "two\n")
    record_comparison_test_push(
      pool,
      scope,
      alice,
      "feature",
      first,
      second,
      confirmation="",
    )
    {
      let lock = @repository.repository_write_lock(root, repo)
      defer lock.close()
      let captured = capture_comparisons(pool, scope, dir)
      assert_eq(captured[0].source_sha, second)
      assert_true(
        @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/comparisons/"]).contains(
          second,
        ),
      )
      // Drop the capture without publishing, as after interruption.
    }
    try require_current_merge_comparison(pool, dir, mr) catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted a review against the superseded source")
    }
    let zero = "0".repeat(first.length())
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/feature"]))
    record_comparison_test_push(pool, scope, alice, "feature", second, zero)
    assert_true(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    let missing = require_merge_request(pool, scope, mr.number)
    assert_eq(merge_comparison_status(missing), "branches_unavailable")
    assert_true(
      merge_readiness(pool, scope, missing, Some(current_comparison(missing)))
      is Blocked(code="comparison_unavailable", ..),
    )
    try
      enqueue_merge(
        pool,
        scope,
        dir,
        alice,
        missing.number,
        observed_merge(missing),
      )
    catch {
      ObservationConflict(field=Comparison, ..) => ()
      err => raise err
    } noraise {
      _ => fail("queued an unavailable comparison")
    }
    assert_eq(missing.range_activity_id, 1L)
    assert_eq(
      @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/comparisons/"]),
      "",
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/feature", first]))
    record_comparison_test_push(pool, scope, alice, "feature", zero, first)
    {
      let lock = @repository.repository_write_lock(root, repo)
      defer lock.close()
      let captured = capture_comparisons(pool, scope, dir)
      assert_true(captured[0].same_revision())
      assert_eq(
        @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/comparisons/"]),
        "",
      )
      let (state, revision) = compare_input(dir, captured[0])
      assert_true(revision is None)
      publish_comparisons(pool, scope, dir, [(captured[0], state, revision)], (
        _,
        _,
      ) => ())
    }
    let restored = require_merge_request(pool, scope, mr.number)
    let history = list_merge_activity(pool, restored, 1L)
    assert_eq(history.map(event => event.kind), [
      "source_restored", "source_deleted", "opened",
    ])
    assert_eq(history[0].before_sha, None)
    assert_eq(history[0].after_sha, Some(first))
    assert_eq(history[1].before_sha, Some(second))
    assert_eq(history[1].after_sha, None)
    assert_eq(merge_comparison_status(restored), "current")
    assert_eq(restored.head_sha, Some(first))
    assert_eq(restored.range_activity_id, 1L)
    record_comparison_test_push(
      pool,
      scope,
      alice,
      "feature",
      first,
      second,
      confirmation="aborted",
    )
    assert_false(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    assert_eq(
      require_merge_request(pool, scope, mr.number).comparison_requested,
      restored.comparison_requested,
    )
  })
}

///|
async test "a coalesced source round trip cannot authorize an old job or check grant" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let owner = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, owner, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "first")
    let mr = create_merge_request(
      pool, scope, dir, owner, "Topic", "", "topic", "master", false,
    )
    approve_merge_checks(pool, scope, dir, owner, mr)
    enqueue_merge(pool, scope, dir, owner, mr.number, observed_merge(mr))
    let next = @test_support.merge_test_commit(dir, "topic", head, "second")
    let key = @identity.random_hex(16)
    record_comparison_test_push(
      pool,
      scope,
      owner,
      "topic",
      head,
      next,
      key~,
      git_dir=dir,
    )
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/topic", head, next]),
    )
    let admin = @identity.active_user_by_name(pool, "admin")
    record_comparison_test_push(
      pool,
      scope,
      admin,
      "topic",
      next,
      head,
      git_dir=dir,
    )
    let returned = require_merge_request(pool, scope, mr.number)
    // Replaying both phases of an older push cannot change the latest pusher,
    // request another comparison or attach another timeline item.
    record_comparison_test_push(
      pool,
      scope,
      owner,
      "topic",
      head,
      next,
      key~,
      git_dir=dir,
    )
    let events = list_merge_activity(pool, mr, 1L).filter(item => {
      item.before_sha is Some(_)
    })
    assert_eq(events.length(), 2)
    assert_eq(events[0].kind, "force_push")
    assert_eq(events[0].actor_id, Some(admin.id))
    assert_eq(events[0].before_sha, Some(next))
    assert_eq(events[0].after_sha, Some(head))
    assert_eq(events[1].kind, "source_push")
    assert_eq(events[1].actor_id, Some(owner.id))
    assert_eq(events[1].before_sha, Some(head))
    assert_eq(events[1].after_sha, Some(next))
    let live = require_merge_request(pool, scope, mr.number)
    assert_eq(live.comparison_requested, returned.comparison_requested)
    assert_eq(live.check_generation, returned.check_generation)
    assert_eq(live.range_activity_id, mr.range_activity_id)
    assert_eq(live.head_sha, mr.head_sha)
    assert_true(live.check_generation > mr.check_generation)
    assert_true(run_next_merge_job(pool, root))
    assert_eq(
      require_merge_request(pool, scope, mr.number).job_status,
      "failed",
    )
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    try approve_merge_checks(pool, scope, dir, owner, mr) catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted execution approval after source round trip")
    }
  })
}

///|
async test "capture and publication contention retry from fresh refs after 50 ms" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let mut head = @test_support.merge_test_commit(
      dir, "feature", base, "first",
    )
    let mr = create_merge_request(
      pool, scope, dir, alice, "Ready", "", "feature", "master", false,
    )
    let schedule : ComparisonSchedule = { retries: Map([]), }
    for publish in [false, true] {
      let stale = @test_support.merge_test_commit(dir, "feature", head, "stale")
      record_comparison_test_push(pool, scope, alice, "feature", head, stale)
      let ready = @async.Semaphore(1, initial_value=0)
      let proceed = @async.Semaphore(1, initial_value=0)
      @async.with_task_group(group => {
        let worker = group.spawn(() => {
          scan_comparisons(pool, schedule~, now=() => 0L, row => {
            if !publish {
              ready.release()
              proceed.acquire()
            }
            refresh_repository_comparisons(pool, root, row, (_, _) => (), compare=(
              dir,
              input,
            ) => {
              let result = compare_input(dir, input)
              ready.release()
              proceed.acquire()
              result
            })
          })
        })
        @async.with_timeout(10000, () => ready.acquire())
        let writer = @repository.repository_write_lock(root, repo)
        defer writer.close()
        proceed.release()
        assert_false(@async.with_timeout(10000, () => worker.wait()))
        assert_eq(schedule.wait_ms(0L), 50)
        assert_eq(@store.due_comparisons(pool, scope.id).length(), 1)
        assert_eq(!@store.comparison_work(pool, scope.id).is_empty(), publish)
        assert_eq(
          require_merge_request(pool, scope, mr.number).head_sha,
          Some(head),
        )
        guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
          fail("worker held its lock during backoff")
        }
        defer work.close()
        assert_true(
          refresh_repository_comparisons(pool, root, scope, (_, _) => ())
          is Idle,
        )
        head = @test_support.merge_test_commit(dir, "feature", stale, "latest")
        record_comparison_test_push(pool, scope, alice, "feature", stale, head)
      })
      assert_true(
        scan_comparisons(pool, schedule~, now=() => 50L, row => {
          refresh_repository_comparisons(pool, root, row, (_, _) => ())
        }),
      )
      let latest = require_merge_request(pool, scope, mr.number)
      assert_eq(latest.head_sha, Some(head))
      assert_eq(latest.comparison_processed, latest.comparison_requested)
      assert_true(schedule.retries.is_empty())
      assert_true(@store.comparison_work(pool, scope.id).is_empty())
      assert_eq(
        @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/comparisons/"]),
        "",
      )
    }
  })
}

///|
async test "comparison scans page past busy and failing repositories and cap independent backoff" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let ids = []
    let merges = []
    for i in 0..<18 {
      let name = "pending-\{i}"
      ignore(@db_test.seed_named_repository(pool, name))
      let scope = @repository.repository_scope(pool, alice, {
        owner: "alice",
        name,
      })
      ids.push(scope.id)
      merges.push(
        pool.with_transaction(tx => {
          @store.insert_merge(
            tx,
            scope.id,
            1L,
            alice.id,
            "Test",
            "",
            "feature",
            "master",
            false,
            None,
          )
        }),
      )
    }
    let schedule : ComparisonSchedule = { retries: Map([]), }
    let visited = []
    let mut clock = 0L
    async fn scan() -> Bool {
      visited.clear()
      scan_comparisons(pool, schedule~, now=() => clock, row => {
        visited.push(row.id)
        if row.id == ids[0] || (row.id == ids[16] && clock == 49L) {
          Contended
        } else if row.id == ids[1] && clock == 0L {
          fail("simulated repository failure")
        } else {
          Processed
        }
      })
    }
    assert_true(scan())
    assert_eq(visited, ids)
    assert_eq(schedule.retries.length(), 1)
    clock = 49L
    assert_true(scan())
    assert_false(visited.contains(ids[0]))
    assert_true(visited.contains(ids[1]))
    assert_eq(schedule.retries.length(), 2)
    assert_eq(schedule.wait_ms(clock), 1)
    clock = 50L
    for delay in [100, 200, 400, 800, 1000, 1000] {
      assert_true(scan())
      assert_eq(schedule.retries[ids[0]].delay, delay)
      clock += delay.to_int64()
    }
    assert_eq(schedule.retries.length(), 1)
    ignore(@db_test.delete_merge_request(pool, merges[0]))
    assert_true(scan())
    assert_true(schedule.retries.is_empty())
    assert_eq(schedule.wait_ms(clock), 1000)
  })
}

///|
async test "cancellation interrupts comparison work and leaves the capture recoverable" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let first = @test_support.merge_test_commit(dir, "feature", base, "first")
    let mr = create_merge_request(
      pool, scope, dir, alice, "Ready", "", "feature", "master", false,
    )
    let next = @test_support.merge_test_commit(dir, "feature", first, "next")
    record_comparison_test_push(pool, scope, alice, "feature", first, next)
    let captured = @async.Semaphore(1, initial_value=0)
    @async.with_task_group(group => {
      let worker = group.spawn(() => {
        scan_comparisons(pool, row => {
          refresh_repository_comparisons(pool, root, row, (_, _) => (), compare=(
            _,
            _,
          ) => {
            captured.release()
            @async.sleep(30000)
            fail("cancellation did not interrupt comparison")
          })
        })
      })
      @async.with_timeout(10000, () => captured.acquire())
      worker.cancel()
      try worker.wait() catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      } noraise {
        _ => fail("comparison swallowed cancellation")
      }
    })
    assert_eq(@store.comparison_work(pool, scope.id).length(), 1)
    ignore(@db_test.poll_comparison(pool, mr.id))
    assert_true(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    assert_eq(
      require_merge_request(pool, scope, mr.number).head_sha,
      Some(next),
    )
    assert_true(@store.comparison_work(pool, scope.id).is_empty())
  })
}
