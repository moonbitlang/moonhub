///|
async test "stacked MRs auto-retarget direct child on parent merge and survive source branch deletion" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")

    let sha1 = @test_support.merge_test_commit(dir, "feat-1", base, "layer 1\n")
    let sha2 = @test_support.merge_test_commit(dir, "feat-2", sha1, "layer 2\n")
    let _sha3 = @test_support.merge_test_commit(
      dir, "feat-3", sha2, "layer 3\n",
    )
    let _unrelated = @test_support.merge_test_commit(
      dir, "unrelated", base, "other\n",
    )

    let mr1 = create_merge_request(
      pool, scope, dir, actor, "Layer 1", "", "feat-1", "master", false,
    )
    let mr2 = create_merge_request(
      pool, scope, dir, actor, "Layer 2", "", "feat-2", "feat-1", false,
    )
    let mr3 = create_merge_request(
      pool, scope, dir, actor, "Layer 3", "", "feat-3", "feat-2", false,
    )
    let mr_other = create_merge_request(
      pool, scope, dir, actor, "Unrelated", "", "unrelated", "master", false,
    )

    // Unrelated PR targeting master is not considered stacked.
    let other_stack = merge_stack(pool, scope, mr_other)
    assert_false(other_stack.is_stacked())
    assert_eq(other_stack.items.length(), 1)

    // Full 3-layer stack detected from middle MR.
    let stack = merge_stack(pool, scope, mr2)
    assert_true(stack.is_stacked())
    assert_eq(stack.base_branch, "master")
    assert_eq(stack.current_index, 1)
    assert_false(stack.has_cycle)
    assert_false(stack.has_fork)
    assert_false(stack.truncated)
    assert_eq(stack.items.map(item => item.number), [
      mr1.number,
      mr2.number,
      mr3.number,
    ])

    // Approve MR2 against feat-1; auto-retarget must dismiss old approval.
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr2.number,
      observed_range(mr2),
      Approve("LGTM on feat-1"),
    )
    assert_eq(merge_review_counts(pool, scope, mr2).0, 1L)

    // Merge MR1 into master.
    enqueue_merge(pool, scope, dir, actor, mr1.number, observed_merge(mr1))
    assert_true(run_next_merge_job(pool, root))
    let mr1_merged = require_merge_request(pool, scope, mr1.number)
    assert_eq(mr1_merged.status, "merged")

    // Delete feat-1 immediately after MR1 merges.
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/feat-1"]))

    // MR2 must already be retargeted to master (open, not closed) with approval dismissed,
    // while MR3 remains targeting feat-2.
    let mr2_after = require_merge_request(pool, scope, mr2.number)
    assert_eq(mr2_after.status, "open")
    assert_eq(mr2_after.target, "master")
    assert_eq(mr2_after.edit_version.0, mr2.edit_version.0 + 1L)
    assert_eq(mr2_after.check_generation, mr2.check_generation + 1L)
    assert_eq(merge_review_counts(pool, scope, mr2_after).0, 0L)

    let mr3_after = require_merge_request(pool, scope, mr3.number)
    assert_eq(mr3_after.status, "open")
    assert_eq(mr3_after.target, "feat-2")

    // Refresh comparisons after deleting feat-1: MR2 must remain current, not branches_unavailable.
    let refreshed_count = refresh_next_merge_request(pool, root, request_run_cancellation=(
      _,
      _,
    ) => ())
    assert_true(refreshed_count)
    let mr2_refreshed = require_merge_request(pool, scope, mr2.number)
    assert_eq(mr2_refreshed.status, "open")
    assert_eq(mr2_refreshed.target, "master")
    assert_eq(mr2_refreshed.comparison_state, "current")
    assert_eq(mr2_refreshed.target_sha, Some(mr1_merged.merged_sha))

    // Activity timeline records retargeted event on MR2.
    let event = @db_test.merge_activity_rows(pool, mr2.id)
    assert_true(event.body.contains("feat-1"))
    assert_true(event.body.contains("master"))

    // Stack now consists of [MR2, MR3] onto master.
    let stack_after = merge_stack(pool, scope, mr2_refreshed)
    assert_true(stack_after.is_stacked())
    assert_eq(stack_after.base_branch, "master")
    assert_eq(stack_after.items.map(item => item.number), [
      mr2.number,
      mr3.number,
    ])
  })
}

///|
async test "stacked MRs detect cycles, forks, and depth > 16 and refuse auto-retarget" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")

    // 1. Cycle: cyc-a -> cyc-b and cyc-b -> cyc-a (touch distinct files so merge succeeds without conflict)
    let blob_a = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="a\n",
      )
      .trim()
      .to_owned()
    let blob_b = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="b\n",
      )
      .trim()
      .to_owned()
    let base_tree = @gitops.merge_git(dir, ["ls-tree", base])
    let tree_a = @gitops.merge_git(
        dir,
        ["mktree"],
        input="\{base_tree}100644 blob \{blob_a}\ta.txt\n",
      )
      .trim()
      .to_owned()
    let tree_b = @gitops.merge_git(
        dir,
        ["mktree"],
        input="\{base_tree}100644 blob \{blob_b}\tb.txt\n",
      )
      .trim()
      .to_owned()
    let sha_a = @gitops.merge_git(dir, [
        "commit-tree", tree_a, "-p", base, "-m", "cyc-a",
      ])
      .trim()
      .to_owned()
    let sha_b = @gitops.merge_git(dir, [
        "commit-tree", tree_b, "-p", base, "-m", "cyc-b",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/cyc-a", sha_a]))
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/cyc-b", sha_b]))
    let cyc_1 = create_merge_request(
      pool, scope, dir, actor, "Cycle A", "", "cyc-a", "cyc-b", false,
    )
    let cyc_2 = create_merge_request(
      pool, scope, dir, actor, "Cycle B", "", "cyc-b", "cyc-a", false,
    )
    let cyc_stack = merge_stack(pool, scope, cyc_1)
    assert_true(cyc_stack.is_stacked())
    assert_true(cyc_stack.has_cycle)

    // Merging cyc_1 must refuse to retarget cyc_2 to cyc-b (which equals cyc_2.source).
    enqueue_merge(pool, scope, dir, actor, cyc_1.number, observed_merge(cyc_1))
    assert_true(run_next_merge_job(pool, root))
    let cyc_2_after = require_merge_request(pool, scope, cyc_2.number)
    assert_eq(cyc_2_after.target, "cyc-a")

    // 2. Fork: fork-base -> master with two children fork-c1 -> fork-base and fork-c2 -> fork-base
    let fork_base = @test_support.merge_test_commit(
      dir, "fork-base", base, "fb\n",
    )
    ignore(@test_support.merge_test_commit(dir, "fork-c1", fork_base, "c1\n"))
    ignore(@test_support.merge_test_commit(dir, "fork-c2", fork_base, "c2\n"))
    let mr_fb = create_merge_request(
      pool, scope, dir, actor, "Fork base", "", "fork-base", "master", false,
    )
    let mr_c1 = create_merge_request(
      pool, scope, dir, actor, "Fork child 1", "", "fork-c1", "fork-base", false,
    )
    let mr_c2 = create_merge_request(
      pool, scope, dir, actor, "Fork child 2", "", "fork-c2", "fork-base", false,
    )
    let fork_stack = merge_stack(pool, scope, mr_fb)
    assert_true(fork_stack.is_stacked())
    assert_true(fork_stack.has_fork)
    enqueue_merge(pool, scope, dir, actor, mr_fb.number, observed_merge(mr_fb))
    assert_true(run_next_merge_job(pool, root))
    assert_eq(
      require_merge_request(pool, scope, mr_c1.number).target,
      "fork-base",
    )
    assert_eq(
      require_merge_request(pool, scope, mr_c2.number).target,
      "fork-base",
    )

    // 3. Stack exceeding max depth (17 layers): refuses automatic retargeting and truncates view.
    let mut prev_branch = "master"
    let mut prev_sha = @gitops.branch_sha(dir, "master")
    let deep_mrs : Array[MergeRequest] = []
    for i = 1; i <= 17; i = i + 1 {
      let branch = "deep-\{i}"
      let sha = @test_support.merge_test_commit(
        dir,
        branch,
        prev_sha,
        "deep \{i}\n",
      )
      let mr = create_merge_request(
        pool,
        scope,
        dir,
        actor,
        "Deep \{i}",
        "",
        branch,
        prev_branch,
        false,
      )
      deep_mrs.push(mr)
      prev_branch = branch
      prev_sha = sha
    }
    let deep_stack = merge_stack(pool, scope, deep_mrs[0])
    assert_true(deep_stack.is_stacked())
    assert_true(deep_stack.truncated)
    assert_eq(deep_stack.items.length(), max_stack_depth)

    // Merging layer 1 of a 17-layer stack refuses auto-retarget.
    enqueue_merge(
      pool,
      scope,
      dir,
      actor,
      deep_mrs[0].number,
      observed_merge(deep_mrs[0]),
    )
    assert_true(run_next_merge_job(pool, root))
    assert_eq(
      require_merge_request(pool, scope, deep_mrs[1].number).target,
      "deep-1",
    )
  })
}

///|
async test "merge queue publication auto-retargets direct stacked child MR" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")

    save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Set(MergeQueuePolicy::default()),
      }),
    )

    let sha1 = @test_support.merge_test_commit(dir, "q-feat-1", base, "q1\n")
    ignore(@test_support.merge_test_commit(dir, "q-feat-2", sha1, "q2\n"))
    let mr1 = create_merge_request(
      pool, scope, dir, actor, "Queued Base", "", "q-feat-1", "master", false,
    )
    let mr2 = create_merge_request(
      pool, scope, dir, actor, "Stacked Child", "", "q-feat-2", "q-feat-1", false,
    )
    enqueue_merge(pool, scope, dir, actor, mr1.number, observed_merge(mr1))
    let entry = @store.queued(pool, mr1.id).unwrap().id
    let candidate = calculate_comparison(
      dir,
      @gitops.compare_branches(dir, mr1.source, mr1.target),
    )
    prepare_queue_group(
      pool,
      dir,
      mr1,
      entry,
      base,
      candidate,
      [],
      actor,
      MergeQueuePolicy::default(),
    )
    let group = @store.queue_group(pool, entry).unwrap()
    publish_queue_batch(pool, scope, dir, "master", base, [
      {
        mr: mr1,
        entry,
        job_id: @store.job(pool, mr1.id).unwrap().job_id,
        actor: actor.id,
        group: group.id,
        sha: group.head_sha,
        source_sha: sha1,
      },
    ])
    let mr1_after = require_merge_request(pool, scope, mr1.number)
    assert_eq(mr1_after.status, "merged")
    let mr2_after = require_merge_request(pool, scope, mr2.number)
    assert_eq(mr2_after.status, "open")
    assert_eq(mr2_after.target, "master")
  })
}
