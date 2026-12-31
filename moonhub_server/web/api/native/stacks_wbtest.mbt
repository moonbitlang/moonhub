///|
async test "native API returns implicit MR stack topology" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let read = @identity.create_access_token(pool, actor, "read", "read", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")

    let sha1 = @test_support.merge_test_commit(dir, "feat-1", base, "one\n")
    ignore(@test_support.merge_test_commit(dir, "feat-2", sha1, "two\n"))
    let mr1 = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Layer 1", "", "feat-1", "master", false,
    )
    let mr2 = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Layer 2", "", "feat-2", "feat-1", false,
    )

    let (status, result) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/\{mr2.number}/stack",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      result
      is {
        "base_branch": String("master"),
        "current_index": Number(1, ..),
        "has_cycle": False,
        "has_fork": False,
        "truncated": False,
        "items": [
          {
            "number": String(n1),
            "source_branch": String("feat-1"),
            "target_branch": String("master"),
            "current": False,
            ..
          },
          {
            "number": String(n2),
            "source_branch": String("feat-2"),
            "target_branch": String("feat-1"),
            "current": True,
            ..
          },
        ],
        ..
      } &&
      n1 == mr1.number.to_string() &&
      n2 == mr2.number.to_string(),
    )
  })
}
