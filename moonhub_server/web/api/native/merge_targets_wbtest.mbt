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

///|
async test "MR API creates, filters, sets and clears PR assignees independently from reviewers" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let write = @identity.create_access_token(
      pool, alice, "assignee-write", "write", 1,
    )
    let read = @identity.create_access_token(
      pool, alice, "assignee-read", "read", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "api-assignee",
        @gitops.branch_sha(dir, "master"),
        "change\n",
      ),
    )

    // Non-contributor assignee is rejected on creation.
    let (bad_create, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      write,
      Some({
        "title": "API Assignee",
        "source": "api-assignee",
        "target": "master",
        "assignee": bob.id.0.to_string(),
      }),
      prefix="/-/api/v1",
    )
    assert_eq(bad_create, 400)

    ignore(@db_test.add_bob_to_alice(pool))
    let (created_status, created) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      write,
      Some({
        "title": "API Assignee",
        "source": "api-assignee",
        "target": "master",
        "assignee": bob.id.0.to_string(),
      }),
      prefix="/-/api/v1",
    )
    assert_eq(created_status, 200)
    assert_true(
      created
      is { "number": String("1"), "assignee": { "id": String(aid), .. }, .. } &&
      aid == bob.id.0.to_string(),
    )

    // Filter MR list by assignee.
    let (list_match_code, list_match) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs?status=open&assignee=\{bob.id.0}",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(list_match_code, 200)
    assert_true(list_match is { "items": [Object(_)], .. })

    let (list_miss_code, list_miss) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs?status=open&assignee=\{alice.id.0}",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(list_miss_code, 200)
    assert_true(list_miss is { "items": [], .. })

    // Clear assignee via edit API without touching title/description/target.
    let (clear_code, cleared) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/edit",
      write,
      Some({ "edit_version": "1", "assignee": Json::null() }),
      prefix="/-/api/v1",
    )
    assert_eq(clear_code, 200)
    assert_true(
      cleared is { "assignee": Null, "edit_version": String("2"), .. },
    )

    // Re-assign to author via edit API and confirm no review request is created.
    let (set_code, reassigned) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/edit",
      write,
      Some({ "edit_version": "2", "assignee": alice.id.0.to_string() }),
      prefix="/-/api/v1",
    )
    assert_eq(set_code, 200)
    assert_true(
      reassigned
      is {
        "assignee": { "id": String(aid), .. },
        "edit_version": String("3"),
        ..
      } &&
      aid == alice.id.0.to_string(),
    )
    let mr = @collaboration.require_merge_request(pool, scope, 1L)
    assert_true(
      @collaboration.review_requests(pool, alice, scope, mr).is_empty(),
    )
  })
}
