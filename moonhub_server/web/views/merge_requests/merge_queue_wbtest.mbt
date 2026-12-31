///|
async test "branch protection and pull request forms configure, display and remove a queue entry" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "queued",
        @gitops.branch_sha(dir, "master"),
        "queued\n",
      ),
    )
    let settings = "/alice/demo/settings/branches"
    let (_, page) = @http_test.http_get_path_with_cookie(port, settings, alice)
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    let fields = "csrf_token=\{csrf}&branch=master&approvals=0&merge_queue=on&queue_only_passing=on"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, settings, fields, alice).0.code,
      303,
    )
    assert_true(
      @collaboration.branch_rules(pool, scope)[0].merge_queue is Some(_),
    )
    let mr = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Queued pull request",
      "",
      "queued",
      "master",
      false,
      authorize_checks=false,
    )
    let (_, posted) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/\{mr.number}"
    let (_, before) = @http_test.http_get_path_with_cookie(port, detail, alice)
    assert_true(before.contains("Add to merge queue"))
    let merge_csrf = @http_test.extract_attr(
      before, "name=\"csrf_token\"", "value=\"",
    )
    assert_eq(@db_test.execution_approval_count(pool), 0)
    for action in ["merge", "jump-queue"] {
      assert_eq(
        @http_test.http_post_path_with_cookie(
          port,
          detail + "/" + action,
          "csrf_token=\{merge_csrf}&\{posted}",
          alice,
        ).0.code,
        400,
      )
      assert_eq(
        @http_test.http_post_path_with_cookie(
          port,
          detail + "/" + action,
          "csrf_token=\{merge_csrf}&\{posted}&edit_version=2",
          alice,
        ).0.code,
        409,
      )
    }
    assert_eq(@db_test.execution_approval_count(pool), 0)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).job_status,
      "",
    )
    assert_true(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").is_empty(),
    )
    let fields = "csrf_token=\{merge_csrf}&\{posted}&edit_version=1"
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/merge",
        fields,
        alice,
      ).0.code,
      303,
    )
    assert_eq(@db_test.execution_approval_count(pool), 1)
    let (_, queue) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-queue?branch=master", alice,
    )
    assert_true(queue.contains("Queued pull request"))
    let (_, after) = @http_test.http_get_path_with_cookie(port, detail, alice)
    assert_true(after.contains("Remove from queue"))
    let entry = @http_test.extract_attr(
      after, "name=\"queue_entry\"", "value=\"",
    )
    let fields = "csrf_token=\{merge_csrf}&queue_entry=\{entry}"
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/dequeue",
        fields,
        alice,
      ).0.code,
      303,
    )
    assert_true(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").is_empty(),
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/jump-queue",
        "csrf_token=\{merge_csrf}&\{posted}&edit_version=1",
        alice,
      ).0.code,
      303,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/close",
        "csrf_token=\{merge_csrf}&edit_version=1",
        alice,
      ).0.code,
      303,
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).status,
      "closed",
    )
    assert_true(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").is_empty(),
    )
  })
}
