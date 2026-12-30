///|
async test "MR API exposes closing declarations through create read edit list and merge" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "issue-closures", "merge", 1,
    )
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let first = @collaboration.create_issue(
      pool,
      scope,
      actor,
      "First",
      "",
      None,
    )
    let second = @collaboration.create_issue(
      pool,
      scope,
      actor,
      "Second",
      "",
      None,
    )
    let dir = "\{root}/alice/demo.git"
    ignore(
      @test_support.merge_test_commit(
        dir,
        "closing",
        @gitops.branch_sha(dir, "master"),
        "fix\n",
      ),
    )
    let (status, mr) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      token,
      Some({
        "title": "Closes #999",
        "description": "Closes #\{first}",
        "source": "closing",
        "target": "master",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      mr is { "closing_issue_numbers": [String("1")], "merged_by": Null, .. },
    )
    let (_, data) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1",
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      data is { "mr": { "closing_issue_numbers": [String("1")], .. }, .. },
    )
    let (_, data) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      data is { "items": [{ "closing_issue_numbers": [String("1")], .. }], .. },
    )
    let (status, data) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/edit",
      token,
      Some({
        "edit_version": "1",
        "description": "Fixes #\{second}, #\{second}. `Closes #\{first}`",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(data is { "closing_issue_numbers": [String("2")], .. })
    for
      body in (
        [{ "version": "1" }, { "version": "1", "edit_version": "1" }] :
        Array[Json]) {
      let (status, _) = @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/merge",
        token,
        Some(body),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
    }
    let (status, data) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/merge",
      token,
      Some({ "version": "1", "edit_version": "2" }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      data
      is {
        "closing_issue_numbers": [String("2")],
        "status": String("open"),
        ..
      },
    )
    assert_eq(@collaboration.require_issue(pool, scope, second).status, "open")
    assert_true(@collaboration.run_next_merge_job(pool, root))
    let (_, data) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1",
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      data
      is {
        "mr": {
          "closing_issue_numbers": [String("2")],
          "status": String("merged"),
          "merged_by": { "id": String(id), "display_name": String(name), .. },
          ..
        },
        ..
      } &&
      id == actor.id.0.to_string() &&
      name == actor.display_name,
    )
    let (_, page) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs?status=merged",
      token,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      page
      is {
        "items": [
          {
            "merged_by": { "id": String(id), "display_name": String(name), .. },
            ..
          },
        ],
        ..
      } &&
      id == actor.id.0.to_string() &&
      name == actor.display_name,
    )
    assert_eq(@collaboration.require_issue(pool, scope, first).status, "open")
    assert_eq(
      @collaboration.require_issue(pool, scope, second).status,
      "closed",
    )
  })
}
