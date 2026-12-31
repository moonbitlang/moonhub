///|
async test "MR API preserves omitted metadata and deletes only authorized plain comments" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice_cookie = sessions.alice
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let write = @identity.create_access_token(pool, alice, "author", "write", 1)
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let reviewer = @identity.create_access_token(
      pool, admin, "reviewer", "write", 1,
    )
    let contributor_token = @identity.create_access_token(
      pool, bob, "member", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "metadata", base, "metadata\n"))
    let (status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      write,
      Some({
        "title": "Original",
        "description": "Keep me",
        "source": "metadata",
        "target": "master",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    let path = "/repos/alice/demo/mrs/1"
    let initial = @collaboration.require_merge_request(pool, scope, 1L)
    @collaboration.submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      initial.number,
      {
        head_sha: initial.head_sha.unwrap(),
        target: initial.target,
        merge_base_sha: initial.merge_base_sha.unwrap(),
        check_generation: initial.check_generation,
      },
      Approve("Reviewed"),
    )
    let initial_generation : Int64 = @db_test.check_generation(pool, initial.id)
    let (unknown, _) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "edit_version": "1", "title": "Bad", "decision": "approved" }),
      prefix="/-/api/v1",
    )
    assert_eq(unknown, 400)
    let (denied, _) = @http_test.api_request(
      port,
      path + "/edit",
      read,
      Some({ "edit_version": "1", "title": "Denied" }),
      prefix="/-/api/v1",
    )
    assert_eq(denied, 403)
    let (empty, _) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "edit_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(empty, 400)
    let (edited, result) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "edit_version": "1", "title": "English title" }),
      prefix="/-/api/v1",
    )
    assert_eq(edited, 200)
    assert_true(
      result
      is {
        "title": String("English title"),
        "description": String("Keep me"),
        "edit_version": String("2"),
        "head": { "sha": String(_), .. },
        ..
      },
    )
    let (stale, error) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "edit_version": "1", "title": "Stale" }),
      prefix="/-/api/v1",
    )
    assert_eq(stale, 400)
    assert_true(
      error is { "error": { "code": String("stale_version"), .. }, .. },
    )
    let (invalid, _) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "edit_version": "2", "title": " " }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    let (cleared, result) = @http_test.api_request(
      port,
      path + "/edit",
      write,
      Some({ "edit_version": "2", "description": "" }),
      prefix="/-/api/v1",
    )
    assert_eq(cleared, 200)
    assert_true(
      result
      is {
        "title": String("English title"),
        "description": String(""),
        "edit_version": String("3"),
        ..
      },
    )
    let latest = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(@collaboration.merge_review_counts(pool, scope, latest).0, 1L)
    assert_eq(latest.range_activity_id, initial.range_activity_id)
    {
      let generation : Int64 = @db_test.check_generation(pool, initial.id)
      assert_eq(generation, initial_generation)
    }
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))
    let (forbidden, _) = @http_test.api_request(
      port,
      path + "/edit",
      contributor_token,
      Some({ "edit_version": "3", "title": "Unauthorized" }),
      prefix="/-/api/v1",
    )
    assert_eq(forbidden, 403)
    let (commented, _) = @http_test.api_request(
      port,
      path + "/comment",
      contributor_token,
      Some({ "body": "Duplicate review" }),
      prefix="/-/api/v1",
    )
    assert_eq(commented, 200)
    let mr = @collaboration.require_merge_request(pool, scope, 1L)
    let id = @collaboration.list_merge_activity(pool, mr, 1L)[0].id.to_string()
    let (_, detail) = @http_test.api_request(
      port,
      path,
      write,
      None,
      prefix="/-/api/v1",
    )
    guard detail is { "activity": Array(items), .. } else {
      fail("activity missing")
    }
    assert_true(
      items[0] is { "id": String(comment_id), "actor_id": String(actor_id), .. } &&
      comment_id == id &&
      actor_id == bob.id.to_string(),
    )
    let (denied, _) = @http_test.api_request(
      port,
      path + "/delete-comment",
      read,
      Some({ "version": "1", "comment": id }),
      prefix="/-/api/v1",
    )
    assert_eq(denied, 403)
    let (stale, error) = @http_test.api_request(
      port,
      path + "/delete-comment",
      contributor_token,
      Some({ "version": "2", "comment": id }),
      prefix="/-/api/v1",
    )
    assert_eq(stale, 400)
    assert_true(
      error is { "error": { "code": String("stale_version"), .. }, .. },
    )
    let (deleted, _) = @http_test.api_request(
      port,
      path + "/delete-comment",
      contributor_token,
      Some({ "version": "1", "comment": id }),
      prefix="/-/api/v1",
    )
    assert_eq(deleted, 200)
    let (_, detail) = @http_test.api_request(
      port,
      path,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(!detail.stringify().contains("Duplicate review"))
    let (_, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice_cookie,
    )
    assert_true(!html.contains("Duplicate review"))
    let (restored, _) = @http_test.api_request(
      port,
      path + "/restore-comment",
      reviewer,
      Some({ "version": "1", "comment": id }),
      prefix="/-/api/v1",
    )
    assert_eq(restored, 200)
    let (_, detail) = @http_test.api_request(
      port,
      path,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(detail.stringify().contains("Duplicate review"))
    let (missing, _) = @http_test.api_request(
      port,
      path + "/delete-comment",
      write,
      Some({ "version": "1", "comment": "9223372036854775807" }),
      prefix="/-/api/v1",
    )
    assert_eq(missing, 404)
  })
}
