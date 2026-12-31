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
