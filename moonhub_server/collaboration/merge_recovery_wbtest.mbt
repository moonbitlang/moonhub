///|
async test "recovering a merge must preserve the latest confirmed pusher after a round trip" {
  for round_trip in [true, false] {
    @test_support.with_repository_test_data((pool, root) => {
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let git_dir = repo.git_dir(root)
      let alice = @identity.active_user_by_name(pool, "alice")
      let scope = @repository.repository_scope(pool, alice, repo)
      @repository.set_pipeline_push_enabled(pool, root, alice, repo, true)
      let base = @gitops.branch_sha(git_dir, "master")
      let admin = @identity.active_user_by_name(pool, "admin")
      let number = create_issue(pool, scope, alice, "Recover", "", None)
      ignore(
        @test_support.merge_test_commit(git_dir, "feature", base, "source\n"),
      )
      let mr = create_merge_request(
        pool,
        scope,
        git_dir,
        alice,
        "Recover",
        "Closes #\{number}",
        "feature",
        "master",
        false,
      )
      enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
      // Abort database finalization after Git publishes the receipt.
      @db_test.reject_issue_closure(pool)
      try run_next_merge_job(pool, root) catch {
        _ => ()
      } noraise {
        _ => fail("expected interrupted finalization")
      }
      @db_test.allow_issue_closure(pool)
      let result = @gitops.branch_sha(git_dir, "master")
      assert_eq(@store.job(pool, mr.id).unwrap().result_sha, result)
      assert_true(result != base)
      let advanced = @test_support.merge_test_commit(
        git_dir, "master", result, "later push\n",
      )
      record_comparison_test_push(
        pool,
        scope,
        admin,
        "master",
        result,
        advanced,
        workflow_events=!round_trip,
      )
      if round_trip {
        ignore(
          @gitops.merge_git(git_dir, [
            "update-ref", "refs/heads/master", result, advanced,
          ]),
        )
        record_comparison_test_push(
          pool, scope, admin, "master", advanced, result,
        )
      }
      ignore(
        @gitops.merge_git(git_dir, ["update-ref", "refs/heads/release", base]),
      )
      save_branch_rule(
        pool,
        scope,
        git_dir,
        alice,
        "release",
        Protect({
          approvals: 1L,
          checks: [],
          allow_self_approval: false,
          merge_queue: Clear,
        }),
        require_last_push_approval=true,
      )
      let author = if round_trip { alice } else { admin }
      let reviewer = if round_trip { admin } else { alice }
      let second = create_merge_request(
        pool, scope, git_dir, author, "Publish", "", "master", "release", false,
      )
      submit_merge_review(
        pool,
        scope,
        git_dir,
        reviewer,
        second.number,
        observed_range(second),
        Approve(""),
      )
      let expected = if round_trip { 0L } else { 1L }
      assert_eq(merge_review_counts(pool, scope, second), (expected, 0L))
      assert_true(run_next_merge_job(pool, root))
      assert_false(run_next_merge_job(pool, root))
      finish_merge(pool, mr, alice.id, result)
      let current = require_merge_request(pool, scope, second.number)
      let head = if round_trip { result } else { advanced }
      assert_eq(@gitops.branch_sha(git_dir, "master"), head)
      assert_eq(current.check_generation, second.check_generation)
      assert_eq(current.comparison_requested, second.comparison_requested)
      assert_eq(merge_review_counts(pool, scope, current), (expected, 0L))
      assert_true(
        pool.with_read_snapshot(reader => {
          queue_execution_approved(reader, scope.team_id, current, head)
        }),
      )
      if round_trip {
        let refreshed = refresh_merge_request(pool, scope, git_dir, current)
        submit_merge_review(
          pool,
          scope,
          git_dir,
          admin,
          refreshed.number,
          observed_range(refreshed),
          Approve(""),
        )
        assert_eq(merge_review_counts(pool, scope, refreshed), (0L, 0L))
      } else {
        let events = @db_test.ref_events(pool, scope.id)
        assert_eq(events.map(e => e.commit_sha), [advanced, result])
        let latest = pool.with_transaction(tx => {
          @store.ref_actor(tx, scope.team_id, scope.id, "master", advanced)
        })
        assert_eq(latest.unwrap().actor_id, admin.id)
      }
      assert_eq(@db_test.merge_ref_event_count(pool), 1)
      assert_eq(@db_test.merge_activity_count(pool, mr.id), 1L)
      assert_eq(
        require_merge_request(pool, scope, mr.number).job_status,
        "succeeded",
      )
      let issue = require_issue(pool, scope, number)
      assert_eq(issue.status, "closed")
      assert_eq(
        list_issue_activity(pool, issue, 1L)
        .filter(a => a.kind == "close")
        .length(),
        1,
      )
    })
  }
}

///|
async test "schema 87 ambiguous execution grant needs explicit reapproval before enqueue" {
  @db_test.with_ssh_test_db(legacy=true, pool => {
    @test_support.with_git_test_repo((_, dir) => {
      let base = @gitops.branch_sha(dir, "master")
      let head = @test_support.merge_test_commit(dir, "topic", base, "change\n")
      @db_test.seed_legacy_queue_approval(pool, base, head)
      @database.initialize_db(
        pool,
        pr_ref_evidence=@db_test.fixture_pr_evidence(pool),
      )
      ignore(@gitops.merge_git(dir, ["update-ref", "refs/pull/42/head", head]))
      ignore(
        @gitops.merge_git(dir, [
          "update-ref", "refs/moonhub/current/42/target", base,
        ]),
      )
      assert_eq(
        @db_test.schema_version(pool),
        @database.database_schema_version,
      )
      assert_eq(@db_test.execution_approval_targets(pool), [None])
      @db_test.move_repository_to_workshop(pool)
      let repo : @domain.RepoId = { owner: "workshop", name: "demo", }
      let alice = @identity.active_user_by_name(pool, "alice")
      let scope = @repository.repository_scope(pool, alice, repo)
      let mr = require_merge_request(pool, scope, 42L)
      // A poll can still find the original manager's push.
      let push = pool.with_transaction(tx => {
        @store.ref_actor(tx, scope.team_id, scope.id, mr.source, head)
      })
      assert_eq(push.unwrap().actor_id, alice.id)
      prepare_merge_checks(pool, scope, dir, mr, workflows=["ci.yml"])
      assert_eq(merge_checks(pool, mr).map(c => c.state), [
        "awaiting_approval", "awaiting_approval",
      ])
      try
        enqueue_merge(pool, scope, dir, alice, mr.number, observed_merge(mr))
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("manager push revived an ambiguous grant")
      }
      assert_true(@store.queued(pool, mr.id) is None)
      for
        stale in [
          { ..mr, check_generation: mr.check_generation - 1L, },
          { ..mr, head_sha: Some(base), },
          { ..mr, target: "old-target", },
        ] {
        try approve_merge_checks(pool, scope, dir, alice, stale) catch {
          @domain.StaleVersion(_) => ()
          err => raise err
        } noraise {
          _ => fail("stale approval accepted")
        }
      }
      @db_test.set_team_role(pool, scope.team_id, alice.id, "member")
      try approve_merge_checks(pool, scope, dir, alice, mr) catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("demoted manager approved execution")
      }
      assert_eq(@db_test.execution_approval_targets(pool), [None])
      @db_test.set_team_role(pool, scope.team_id, alice.id, "owner")
      let admin = @identity.active_user_by_name(pool, "admin")
      @db_test.seed_other_target_approval(pool, mr.id, admin.id)
      approve_merge_checks(pool, scope, dir, admin, mr)
      assert_eq(@db_test.execution_approval_targets(pool), [
        None,
        Some("old-target"),
      ])
      assert_eq(merge_checks(pool, mr).map(c => c.state), [
        "awaiting_approval", "awaiting_approval",
      ])
      approve_merge_checks(pool, scope, dir, alice, mr)
      assert_eq(merge_checks(pool, mr).map(c => c.state), ["pending", "pending"])
      approve_merge_checks(pool, scope, dir, alice, mr)
      assert_eq(@db_test.execution_approval_targets(pool), [
        Some("master"),
        Some("old-target"),
      ])
      enqueue_merge(pool, scope, dir, alice, mr.number, observed_merge(mr))
      assert_true(@store.queued(pool, mr.id) is Some(_))
    })
  })
}
