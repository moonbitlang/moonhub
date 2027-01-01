///|
async test "merged pull request source branch deletion checks permissions protection open PRs and head SHA" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, alice, repo)
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))
    let master = @gitops.branch_sha(git_dir, "master")
    let source_sha = @test_support.merge_test_commit(
      git_dir, "feature/cleanup", master, "cleanup change\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Cleanup feature", "", "feature/cleanup", "master",
      false,
    )
    // Open PR cannot delete its source branch.
    assert_false(can_delete_merged_source_branch(pool, scope, git_dir, mr))
    try
      delete_merged_source_branch(
        pool,
        scope,
        git_dir,
        alice,
        mr,
        expected_sha=source_sha,
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("deleted source branch of an open pull request")
    }
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    assert_true(run_next_merge_job(pool, root))
    let merged = require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged")
    assert_true(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    // Non-author non-manager contributor cannot delete the source branch.
    try
      delete_merged_source_branch(
        pool,
        scope,
        git_dir,
        bob,
        merged,
        expected_sha=source_sha,
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non-author non-manager deleted source branch")
    }
    // Wrong expected head SHA is rejected.
    try
      delete_merged_source_branch(
        pool,
        scope,
        git_dir,
        alice,
        merged,
        expected_sha=master,
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("mismatched head SHA deleted source branch")
    }
    // Protected branch cannot be deleted.
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "feature/cleanup",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    assert_false(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    try
      delete_merged_source_branch(
        pool,
        scope,
        git_dir,
        alice,
        merged,
        expected_sha=source_sha,
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("deleted protected source branch")
    }
    save_branch_rule(pool, scope, git_dir, alice, "feature/cleanup", Remove)
    assert_true(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    // Branch referenced by another open PR (as target) cannot be deleted.
    ignore(
      @test_support.merge_test_commit(
        git_dir, "feature/stacked", source_sha, "stacked change\n",
      ),
    )
    let stacked = create_merge_request(
      pool, scope, git_dir, alice, "Stacked PR", "", "feature/stacked", "feature/cleanup",
      false,
    )
    assert_false(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    try
      delete_merged_source_branch(
        pool,
        scope,
        git_dir,
        alice,
        merged,
        expected_sha=source_sha,
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("deleted source branch referenced by open pull request")
    }
    edit_merge_request(pool, scope, alice, stacked, Close(git_dir))
    assert_true(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    // Branch that received a new commit since merge cannot be deleted.
    let advanced = @test_support.merge_test_commit(
      git_dir, "feature/cleanup", source_sha, "extra commit\n",
    )
    assert_true(advanced != source_sha)
    assert_false(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    try
      delete_merged_source_branch(
        pool,
        scope,
        git_dir,
        alice,
        merged,
        expected_sha=source_sha,
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("deleted source branch that received new commits")
    }
    ignore(
      @gitops.merge_git(git_dir, [
        "update-ref", "refs/heads/feature/cleanup", source_sha,
      ]),
    )
    assert_true(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    // Author deletes the merged source branch; ref disappears and activity is recorded.
    delete_merged_source_branch(
      pool,
      scope,
      git_dir,
      alice,
      merged,
      expected_sha=source_sha,
    )
    assert_eq(
      @gitops.branch_shas(git_dir, ["feature/cleanup"]).get("feature/cleanup"),
      None,
    )
    assert_false(can_delete_merged_source_branch(pool, scope, git_dir, merged))
    let activity = list_merge_activity(pool, merged, 1L)
    assert_true(activity.iter().any(item => item.kind == "source_deleted"))
  })
}
