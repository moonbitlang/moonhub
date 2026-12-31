///|
async test "MR edit API retargets atomically and returns historical target context" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(
      pool, actor, "retarget", "write", 1,
    )
    let read = @identity.create_access_token(pool, actor, "read", "read", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    ignore(
      @gitops.merge_git(dir, [
        "update-ref",
        "refs/heads/release",
        @gitops.branch_sha(dir, "master"),
      ]),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "master"),
        "source\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Original", "Keep description", "feature", "master",
      false,
    )
    let path = "/repos/alice/demo/mrs/" + mr.number.to_string()
    let (denied, _) = @http_test.api_request(
      port,
      path + "/edit",
      read,
      Some({ "target": "release", "edit_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(denied, 403)
    let (invalid, _) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({
        "target": "missing",
        "title": "Must roll back",
        "edit_version": "1",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).title,
      "Original",
    )
    let approvals = @db_test.execution_approval_targets(pool)
    let (status, result) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "target": "release", "edit_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_eq(@db_test.execution_approval_targets(pool), approvals)
    assert_true(
      result
      is {
        "base": { "ref": String("release"), .. },
        "title": String("Original"),
        "description": String("Keep description"),
        "edit_version": String("2"),
        ..
      },
    )
    let (stale, error) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "target": "master", "edit_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(stale, 400)
    assert_true(
      error is { "error": { "code": String("stale_version"), .. }, .. },
    )
    let (_, historic) = @http_test.api_request(
      port,
      path +
      "/diff?base_sha=\{mr.merge_base_sha.unwrap()}&head_sha=\{mr.head_sha.unwrap()}&target=master",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(historic is { "target": String("master"), .. })
    let (_, current) = @http_test.api_request(
      port,
      path + "/diff",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(current is { "target": String("release"), .. })
    let (noop, result) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "target": "release", "edit_version": "2" }),
      prefix="/-/api/v1",
    )
    assert_eq(noop, 200)
    assert_true(
      result
      is {
        "edit_version": String("2"),
        "base": { "ref": String("release"), .. },
        ..
      },
    )
  })
}
