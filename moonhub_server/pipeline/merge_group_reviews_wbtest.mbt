///|
async test "a queued approval cannot authorize a deletion exposed by the preceding merge" {
  for
    (policy, maximum, reuse) in [
      ("candidate", 1L, false),
      ("loose", 2L, false),
      ("strict", 2L, false),
      ("candidate", 2L, true),
    ] {
    with_queue_fixture(
      {
        ..@collaboration.MergeQueuePolicy::default(),
        maximum_batch: @v1.Count::new(maximum),
      },
      reviewed_deletion=true,
      check_policy=policy,
      dismiss_stale_approvals=!reuse,
      (pool, root, scope, actor, first, second, base) => {
        let dir = protocol_repo.git_dir(root)
        let first_sha = first.head_sha.unwrap()
        let source = second.head_sha.unwrap()
        assert_eq(
          @gitops.merge_git(dir, ["diff", "--name-only", base, source])
          .trim()
          .to_owned(),
          "second.txt",
        )
        let coordinator = merge_check_provider(pool)
        poll_queue_fixture(pool, root)
        poll_queue_fixture(pool, root)
        let groups = @collaboration.merge_queue_items(
          pool,
          scope,
          Some(actor),
          "master",
        )
        if reuse {
          // A passing group built under the previous rule cannot bypass the
          // newly enabled approval check, even when its parent still matches.
          assert_false(groups[1].candidate_sha.is_empty())
          finish_merge_check(coordinator)
          let rule = @collaboration.branch_rules(pool, scope)[0]
          @collaboration.save_branch_rule(
            pool,
            scope,
            dir,
            actor,
            "master",
            Protect({
              approvals: 1L,
              checks: rule.checks,
              allow_self_approval: false,
              merge_queue: Unchanged,
            }),
            dismiss_stale_approvals=true,
          )
        } else {
          assert_eq(groups[1].candidate_sha, "")
        }
        assert_eq(
          @collaboration.merge_review_counts(pool, scope, second),
          (1L, 0L),
        )
        finish_merge_check(coordinator)
        poll_queue_fixture(pool, root)
        let first_result = @gitops.branch_sha(dir, "master")
        assert_eq(
          @gitops.merge_git(dir, ["show", "master:first.txt"]).trim().to_owned(),
          "first",
        )
        let live = @gitops.compare_commits(dir, source, first_result, "master")
        assert_eq(live.base_sha, first_sha)
        assert_eq(
          @gitops.merge_git(dir, ["diff", "--name-only", live.base_sha, source])
          .trim()
          .to_owned(),
          "first.txt\nsecond.txt",
        )
        poll_queue_fixture(pool, root)
        let blocked = @collaboration.require_merge_request(
          pool,
          scope,
          second.number,
        )
        assert_eq(blocked.job_status, "failed")
        assert_true(blocked.comparison_requested > blocked.comparison_processed)
        assert_eq(
          @collaboration.merge_review_counts(pool, scope, blocked),
          (0L, 0L),
        )
        assert_true(
          @collaboration.merge_queue_items(pool, scope, Some(actor), "master").is_empty(),
        )
        assert_eq(@gitops.branch_sha(dir, "master"), first_result)
      },
    )
  }
}

///|
async test "a failed speculative predecessor leaves the reviewed changes eligible" {
  with_queue_fixture(
    @collaboration.MergeQueuePolicy::default(),
    reviewed_deletion=true,
    (pool, root, scope, actor, _, second, base) => {
      let coordinator = merge_check_provider(pool)
      poll_queue_fixture(pool, root)
      poll_queue_fixture(pool, root)
      finish_merge_check(coordinator, result="failure")
      poll_queue_fixture(pool, root)
      poll_queue_fixture(pool, root)
      let items = @collaboration.merge_queue_items(
        pool,
        scope,
        Some(actor),
        "master",
      )
      assert_eq(items.length(), 1)
      assert_eq(@gitops.branch_sha(protocol_repo.git_dir(root), "master"), base)
      assert_eq(
        @collaboration.merge_review_counts(pool, scope, second),
        (1L, 0L),
      )
      finish_merge_check(coordinator)
      poll_queue_fixture(pool, root)
      assert_eq(
        @gitops.branch_sha(protocol_repo.git_dir(root), "master"),
        items[0].candidate_sha,
      )
    },
  )
}

///|
async test "disabling stale dismissal allows a reviewed dependent candidate in the same batch" {
  with_queue_fixture(
    {
      ..@collaboration.MergeQueuePolicy::default(),
      maximum_batch: @v1.Count::new(2L),
    },
    reviewed_deletion=true,
    dismiss_stale_approvals=false,
    (pool, root, scope, actor, _, second, _) => {
      let coordinator = merge_check_provider(pool)
      poll_queue_fixture(pool, root)
      poll_queue_fixture(pool, root)
      let items = @collaboration.merge_queue_items(
        pool,
        scope,
        Some(actor),
        "master",
      )
      finish_merge_check(coordinator)
      finish_merge_check(coordinator)
      poll_queue_fixture(pool, root)
      assert_eq(
        @gitops.branch_sha(protocol_repo.git_dir(root), "master"),
        items[1].candidate_sha,
      )
      assert_eq(
        @collaboration.require_merge_request(pool, scope, second.number).status,
        "merged",
      )
    },
  )
}
