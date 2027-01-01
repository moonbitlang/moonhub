///|
async test "prereleases and untrusted release publishers do not create runs" {
  @repo_test.with_repository_test_app(github_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo = @test_support.move_demo_to_workshop(pool, root)
    let dir = repo.git_dir(root)
    let off_branch = @test_support.workflow_commit(
      dir,
      @test_support.single_job_workflow.replace_all(
        old="on: workflow_dispatch",
        new="on: release",
      ),
    )
    let sha = @gitops.branch_sha(dir, "master")
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/main", off_branch]),
    )
    let execute = @identity.create_access_token(
      pool, actor, "Execute", "execute", 1,
    )
    let write = @identity.create_access_token(pool, actor, "Write", "write", 1)
    let member_token = @identity.create_access_token(
      pool, bob, "Member", "execute", 1,
    )
    @db_test.add_team_member(pool, 3L, @db_test.bob_id.0, "member")
    let route = "/repos/workshop/demo/releases"
    for
      (tag, target, prerelease, credential) in [
        ("v1.0.0-rc", sha, true, execute),
        ("v1.0.0", sha, false, write),
        ("v1.0.1", sha, false, member_token),
        ("v1.0.2", off_branch, false, execute),
      ] {
      assert_eq(
        @http_test.api_request(
          port,
          route,
          credential,
          Some({
            "tag_name": tag,
            "target_commitish": target,
            "prerelease": prerelease,
          }),
          prefix="/api/v3",
        ).0,
        201,
      )
    }
    assert_true(@pipeline.run_next_ref_event(pool, root))
    assert_false(@pipeline.run_next_ref_event(pool, root))
    let events = @runtime.list_trigger_events(pool, actor, repo)
    assert_eq(events.length(), 2)
    assert_eq(events[0].reference, "refs/tags/v1.0.2")
    assert_eq(events[0].error, "Release commit is not on the default branch.")
    assert_true(events[0].runs.is_empty())
    assert_eq(
      @http_test.api_request(
        port,
        route,
        execute,
        Some({ "tag_name": "v1.0.3", "target_commitish": sha }),
        prefix="/api/v3",
      ).0,
      201,
    )
    @db_test.set_team_role(pool, 3L, @db_test.alice_id, "member")
    assert_true(@pipeline.run_next_ref_event(pool, root))
    let revoked = @runtime.list_trigger_events(pool, actor, repo)[0]
    assert_eq(revoked.reference, "refs/tags/v1.0.3")
    assert_true(revoked.error.contains("repository owner or admin required"))
    assert_true(@runtime.list_runs(pool, actor, repo).is_empty())
  })
}

///|
async test "published subscribes to stable and prerelease publication exactly once" {
  @repo_test.with_repository_test_app(github_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let source = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on: {release: {types: [published]}}",
    )
    let sha = @test_support.workflow_commit(repo.git_dir(root), source)
    ignore(
      @gitops.merge_git(repo.git_dir(root), [
        "update-ref", "refs/heads/master", sha,
      ]),
    )
    let token = @identity.create_access_token(
      pool, actor, "publisher", "execute", 1,
    )
    for (tag, prerelease) in [("v1", false), ("v2-rc", true)] {
      let (status, release) = @http_test.api_request(
        port,
        "/repos/alice/demo/releases",
        token,
        Some({ "tag_name": tag, "prerelease": prerelease }),
        prefix="/api/v3",
      )
      assert_eq(status, 201)
      guard release is { "id": id, .. } else { fail("release missing") }
      assert_eq(
        @http_test.api_request(
          port,
          "/repos/alice/demo/releases/" + id.stringify(),
          token,
          Some({ "draft": false }),
          verb=Patch,
          prefix="/api/v3",
        ).0,
        200,
      )
      assert_true(@pipeline.run_next_ref_event(pool, root))
      assert_false(@pipeline.run_next_ref_event(pool, root))
      let run = @runtime.list_runs(pool, actor, repo)[0]
      assert_eq(run.commit_sha, sha)
      let event = run.context.unwrap().event.unwrap()
      assert_eq(event.get("action"), Some(Json::string("published")))
      assert_true(
        event.get("release")
        is Some({ "prerelease": flag, "tag_name": String(name), .. }) &&
        flag == ToJson::to_json(prerelease) &&
        name == tag,
      )
    }
    assert_eq(@runtime.list_runs(pool, actor, repo).length(), 2)
  })
}
