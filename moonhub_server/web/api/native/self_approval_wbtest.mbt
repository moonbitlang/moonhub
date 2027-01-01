///|
async test "MR API self approval shares branch policy without granting execution or merge scopes" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "self",
        @gitops.branch_sha(dir, "master"),
        "source",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "API self approval", "", "self", "master", false,
    )
    let review = "/repos/alice/demo/mrs/1/review"
    let body : Json = {
      "commit_id": mr.head_sha.unwrap(),
      "merge_base_sha": mr.merge_base_sha.unwrap(),
      "check_generation": mr.check_generation.to_string(),
      "target": mr.target,
      "decision": "approved",
    }
    assert_eq(
      @http_test.api_request(
        port,
        review,
        write,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: true,
        merge_queue: Clear,
      }),
    )
    assert_eq(
      @http_test.api_request(port, review, read, Some(body), prefix="/-/api/v1").0,
      403,
    )
    assert_eq(
      @http_test.api_request(
        port,
        review,
        write,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr).0, 1L)
    assert_eq(
      @http_test.api_request(
        port,
        review,
        write,
        Some({ "version": "2", "decision": "approved" }),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    assert_eq(
      @http_test.api_request(
        port,
        review,
        write,
        Some({
          "commit_id": mr.head_sha.unwrap(),
          "merge_base_sha": mr.merge_base_sha.unwrap(),
          "check_generation": mr.check_generation.to_string(),
          "target": mr.target,
          "decision": "changes_requested",
        }),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @http_test.api_request(
        port,
        review,
        write,
        Some({
          "commit_id": mr.head_sha.unwrap(),
          "merge_base_sha": mr.merge_base_sha.unwrap(),
          "check_generation": mr.check_generation.to_string(),
          "target": mr.target,
          "decision": "withdrawn",
        }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr).0, 0L)
    assert_eq(
      @http_test.api_request(
        port,
        review,
        write,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr).0, 1L)
    for action in ["approve-checks", "merge"] {
      assert_eq(
        @http_test.api_request(
          port,
          "/repos/alice/demo/mrs/1/" + action,
          write,
          Some({ "version": "1" }),
          prefix="/-/api/v1",
        ).0,
        403,
      )
    }
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    assert_eq(
      @http_test.api_request(
        port,
        review,
        write,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr).0, 0L)
  })
}
