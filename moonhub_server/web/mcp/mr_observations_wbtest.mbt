///|
async test "MCP rejects partial observations and stale approvals after identical source tips return" {
  @repo_test.with_repository_test_app(mcp_test_module, (port, pool, root, _) => {
    let author = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let token = @identity.create_access_token(
      pool, reviewer, "review", "merge", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, author, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "first")
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, author, "Topic", "", "topic", "master", false,
    )
    let id : Map[String, Json] = {
      "repository": "alice/demo",
      "number": Json(mr.number.to_string()),
    }
    let (_, result) = mcp_tool(port, token, "moonhub_get_merge_request", id)
    guard result
      is {
        "result": {
          "structuredContent": {
            "mr": {
              "head": { "sha": sha, .. },
              "base": { "ref": target, .. },
              "merge_base_sha": ancestor,
              "check_generation": generation,
              "edit_version": edit,
              ..
            },
            ..
          },
          ..
        },
        ..
      } else {
      fail(result.stringify())
    }
    let review = id.copy()
    review["commit_id"] = sha
    review["target"] = target
    review["merge_base_sha"] = ancestor
    review["check_generation"] = generation
    review["decision"] = "approved"
    let merge = review.copy()
    merge.remove("decision")
    merge.remove("commit_id")
    merge["sha"] = sha
    merge["edit_version"] = edit
    let tools = [
      ("moonhub_review_merge_request", review),
      ("moonhub_merge_merge_request", merge),
      ("moonhub_jump_merge_queue", merge),
    ]
    for (name, args) in tools {
      let partial = args.copy()
      partial.remove("check_generation")
      let (_, data) = mcp_tool(port, token, name, partial)
      assert_true(
        data
        is {
          "result": {
            "isError": True,
            "structuredContent": {
              "error": { "code": "invalid_request", .. },
              ..
            },
            ..
          },
          ..
        },
        msg=data.stringify(),
      )
    }
    let (_, accepted) = mcp_tool(
      port, token, "moonhub_review_merge_request", review,
    )
    assert_true(
      accepted is { "result": { "isError": False, .. }, .. },
      msg=accepted.stringify(),
    )
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr), (1L, 0L))
    let next = @test_support.merge_test_commit(dir, "topic", head, "second")
    let updated = @collaboration.refresh_merge_request(pool, scope, dir, mr)
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/topic", head, next]),
    )
    let restored = @collaboration.refresh_merge_request(
      pool, scope, dir, updated,
    )
    assert_eq(restored.head_sha, mr.head_sha)
    assert_eq(restored.edit_version, mr.edit_version)
    assert_true(restored.check_generation > mr.check_generation)
    for (name, args) in tools {
      let (_, data) = mcp_tool(port, token, name, args)
      assert_true(
        data
        is {
          "result": {
            "isError": True,
            "structuredContent": {
              "error": {
                "code": "stale_generation",
                "status": Number(409, ..),
                ..
              },
              ..
            },
            ..
          },
          ..
        },
        msg=data.stringify(),
      )
    }
    assert_eq(
      @collaboration.merge_review_counts(pool, scope, restored),
      (0L, 0L),
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).job_status,
      "",
    )
    assert_true(
      @collaboration.merge_queue_items(pool, scope, Some(author), "master").is_empty(),
    )
    assert_eq(@gitops.branch_sha(dir, "master"), base)
  })
}
