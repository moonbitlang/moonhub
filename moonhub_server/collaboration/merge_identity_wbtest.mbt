///|
test "noreply local part retains full numeric ID and Git author retains full account name" {
  let key = "a".repeat(63)
  let identity = account_git_identity(@ids.Id::new(9223372036854775807L), key)
  assert_eq(identity.name, key)
  assert_eq(
    identity.email,
    "9223372036854775807+" + "a".repeat(44) + "@users.noreply.moonhub.invalid",
  )
}

///|
async test "disabled merger blocks publication and a new job uses its own actor even with an inactive MR author" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "feature", base, "change\n"))
    let mr = create_merge_request(
      pool, scope, dir, admin, "Change", "", "feature", "master", false,
    )
    enqueue_merge(pool, scope, admin, mr, mr.version)
    @db_test.set_user_status(pool, admin.id, "disabled")
    assert_true(run_next_merge_job(pool, root))
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    let failed = require_merge_request(pool, scope, mr.number)
    assert_eq(failed.job_status, "failed")
    assert_eq(failed.author_name_key, "admin")
    let source = @gitops.branch_sha(dir, "feature")
    let squash = queue_candidate_commit(
      dir, failed, source, base, alice, "squash",
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show", "-s", "--format=format:%an|%ae|%cn|%ce", squash,
      ]),
      "admin|\{admin.id.0}+admin@users.noreply.moonhub.invalid|alice|\{alice.id.0}+alice@users.noreply.moonhub.invalid",
    )
    enqueue_merge(pool, scope, alice, failed, failed.version)
    assert_true(run_next_merge_job(pool, root))
    let merged = require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged", msg=merged.job_error)
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=format:%an|%cn",
        merged.merged_sha,
      ]),
      "alice|alice",
    )
  })
}
