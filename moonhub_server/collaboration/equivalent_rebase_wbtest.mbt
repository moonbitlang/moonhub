///|
async test "preserve_approvals_on_equivalent_rebase carries approvals only on exact patch-id match" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, actor, repo)

    // Give bob team member access so we can test reviewer permission revocation later.
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))

    // Create a multi-line file on master so an upstream edit on line 1 and
    // a feature edit on line 10 change the blob SHA (review_diff_hash differs)
    // while keeping an identical unified diff (git patch-id --stable matches).
    let base_content = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n"
    let base = @test_support.merge_test_commit(
      dir,
      "master",
      @gitops.branch_sha(dir, "master"),
      base_content,
    )
    let feat_content_v1 = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10-feature\n"
    let feat_v1 = @test_support.merge_test_commit(
      dir, "feat-rebase", base, feat_content_v1,
    )

    let mr = create_merge_request(
      pool, scope, dir, actor, "Equivalent rebase", "", "feat-rebase", "master",
      false,
    )
    assert_true(mr.review_patch_id is Some(_))

    // Enable preserve_approvals_on_equivalent_rebase on master.
    save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
      dismiss_stale_approvals=true,
      preserve_approvals_on_equivalent_rebase=true,
    )

    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr.number,
      observed_range(mr),
      Approve("LGTM before rebase"),
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      bob,
      mr.number,
      observed_range(mr),
      RequestChanges("Needs follow-up"),
    )
    assert_eq(merge_review_counts(pool, scope, mr), (1L, 1L))

    // Advance master on line 1 (unrelated to feature's line 10 edit) and
    // rebase feat-rebase onto the new master with the exact same line 10 diff.
    let master_v2_content = "line1-upstream\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n"
    let master_v2 = @test_support.merge_test_commit(
      dir, "master", base, master_v2_content,
    )
    let feat_content_v2 = "line1-upstream\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10-feature\n"
    let feat_v2 = @test_support.merge_test_commit(
      dir, "feat-rebase", master_v2, feat_content_v2,
    )

    let after_rebase = refresh_merge_request(pool, scope, dir, mr)
    assert_eq(after_rebase.head_sha, Some(feat_v2))
    assert_eq(after_rebase.merge_base_sha, Some(master_v2))
    // Blob SHAs changed (review_diff_hash differs), yet patch-id matches!
    assert_true(after_rebase.review_diff_hash != mr.review_diff_hash)
    assert_eq(after_rebase.review_patch_id, mr.review_patch_id)
    // Approval carried forward AND changes_requested was NOT cleared!
    assert_eq(merge_review_counts(pool, scope, after_rebase), (1L, 1L))

    // Audit columns recorded in merge_review and activity logged.
    let carried = @store.latest_carried_approval(pool, mr.id, reviewer.id).unwrap()
    assert_eq(carried.from_commit_sha, feat_v1)
    assert_eq(carried.from_merge_base_sha, base)
    let activities = list_merge_activity(pool, after_rebase, 1L)
    assert_true(
      activities.iter().any(a => a.kind == "approval_carried_forward"),
    )

    // 1-byte code change MUST invalidate the approval immediately.
    let feat_content_v3 = "line1-upstream\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10-feature!\n"
    ignore(
      @test_support.merge_test_commit(
        dir, "feat-rebase", master_v2, feat_content_v3,
      ),
    )
    let after_edit = refresh_merge_request(pool, scope, dir, after_rebase)
    assert_true(after_edit.review_patch_id != mr.review_patch_id)
    assert_eq(merge_review_counts(pool, scope, after_edit), (0L, 1L))

    // Re-approve as bob, then remove bob's contributor access before rebasing:
    // revoked reviewer's approval must NOT carry forward.
    submit_merge_review(
      pool,
      scope,
      dir,
      bob,
      mr.number,
      observed_range(after_edit),
      Approve("Resolved"),
    )
    assert_eq(merge_review_counts(pool, scope, after_edit), (1L, 0L))
    ignore(@db_test.remove_team_member(pool, scope.team_id, bob.id))
    let master_v3_content = "line1-upstream-v3\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n"
    let master_v3 = @test_support.merge_test_commit(
      dir, "master", master_v2, master_v3_content,
    )
    let feat_content_v4 = "line1-upstream-v3\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10-feature!\n"
    ignore(
      @test_support.merge_test_commit(
        dir, "feat-rebase", master_v3, feat_content_v4,
      ),
    )
    let after_revoked = refresh_merge_request(pool, scope, dir, after_edit)
    assert_eq(after_revoked.review_patch_id, after_edit.review_patch_id)
    assert_eq(merge_review_counts(pool, scope, after_revoked), (0L, 0L))
  })
}

///|
async test "auto-retargeted stacked child carries approval forward when target enables preserve_approvals_on_equivalent_rebase" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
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
        merge_queue: Clear,
      }),
      dismiss_stale_approvals=true,
      preserve_approvals_on_equivalent_rebase=true,
    )

    let sha1 = @test_support.merge_test_commit(dir, "s-1", base, "layer1\n")
    ignore(@test_support.merge_test_commit(dir, "s-2", sha1, "layer2\n"))
    let mr1 = create_merge_request(
      pool, scope, dir, actor, "Stack 1", "", "s-1", "master", false,
    )
    let mr2 = create_merge_request(
      pool, scope, dir, actor, "Stack 2", "", "s-2", "s-1", false,
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr2.number,
      observed_range(mr2),
      Approve("LGTM on s-1"),
    )
    assert_eq(merge_review_counts(pool, scope, mr2), (1L, 0L))

    // Merge MR1 into master -> MR2 auto-retargets to master.
    enqueue_merge(pool, scope, dir, actor, mr1.number, observed_merge(mr1))
    assert_true(run_next_merge_job(pool, root))
    assert_true(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )

    let mr2_after = require_merge_request(pool, scope, mr2.number)
    assert_eq(mr2_after.target, "master")
    assert_eq(mr2_after.comparison_state, "current")
    // Approval was carried forward onto master because s-2's patch-id is identical!
    assert_eq(merge_review_counts(pool, scope, mr2_after), (1L, 0L))
  })
}
