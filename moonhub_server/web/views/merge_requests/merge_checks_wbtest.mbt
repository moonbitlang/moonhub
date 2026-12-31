///|
async test "failed review keeps its body and a missing branch leaves the pull request closed" {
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
    let start = @gitops.branch_sha(dir, "master")
    let source = @test_support.merge_test_commit(
      dir,
      "feature",
      start,
      "First revision\n",
      preserve_files=true,
    )
    let base = "/alice/demo/merge-requests"
    let (_, form) = @http_test.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let (created, _) = @http_test.http_post_path_with_cookie(
      port,
      base,
      "csrf_token=\{csrf}&title=Checks&source=feature&target=master",
      alice,
    )
    assert_eq(created.code, 303)
    let (_, posted) = review_fixture(pool, scope)
    let detail = created.headers.get("location").unwrap()
    let (empty_review, empty_page) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/comment",
      "csrf_token=\{csrf}&body=+++",
      alice,
    )
    assert_eq(empty_review.code, 400)
    assert_true(empty_page.contains(">Comment</button>"))
    assert_false(empty_page.contains("Submit review"))
    assert_true(empty_page.contains("comment cannot be empty"))
    assert_true(empty_page.contains("maxlength=\"20000\">   </textarea>"))
    let latest = @test_support.merge_test_commit(
      dir,
      "feature",
      source,
      "Second revision\n",
      preserve_files=true,
    )
    let (stale_review, review_page) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/review",
      "csrf_token=\{csrf}&\{posted}&decision=approved&body=%3Cdraft%3E",
      alice,
    )
    assert_eq(stale_review.code, 409)
    assert_true(review_page.contains("the branches changed"))
    assert_true(review_page.contains("data-review-reopen"))
    assert_true(review_page.contains("data-recovered-review-draft"))
    assert_true(review_page.contains("&lt;draft&gt;</textarea>"))
    assert_true(review_page.contains("name=\"head_sha\" value=\""))
    assert_true(review_page.contains("Updating branch comparison."))
    assert_true(
      @collaboration.refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
      ),
    )
    let before = @collaboration.require_merge_request(pool, scope, 1L)
    let (closed, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/close",
      "csrf_token=\{csrf}&edit_version=\{before.edit_version}",
      alice,
    )
    assert_eq(closed.code, 303)
    let closed = @collaboration.require_merge_request(pool, scope, 1L)
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/feature"]))
    let fields = "csrf_token=\{csrf}&edit_version=\{closed.edit_version}"
    let (rejected, page) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/reopen",
      fields,
      alice,
    )
    assert_eq(rejected.code, 400)
    assert_true(
      page.contains("branch &#39;feature&#39; is missing") ||
      page.contains("is missing or has no commits"),
    )
    assert_true(page.contains("role=\"alert\""))
    let unchanged = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(unchanged.status, "closed")
    assert_eq(unchanged.edit_version, closed.edit_version)
    assert_eq(unchanged.range_activity_id, closed.range_activity_id)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/feature", latest]))
    let (reopened, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/reopen",
      fields,
      alice,
    )
    assert_eq(reopened.code, 303)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, 1L).status,
      "open",
    )
  })
}

///|
async test "automatically discovered workflows appear as optional in the MR page" {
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
    let base = @test_support.workflow_commit(
      dir,
      @test_support.single_job_workflow.replace_all(
        old="workflow_dispatch",
        new="pull_request",
      ),
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature",
        base,
        "optional CI\n",
        preserve_files=true,
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Automatic", "", "feature", "master", false,
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let (coords, _) = review_fixture(pool, scope)
    assert_false(@collaboration.merge_checks(pool, mr)[0].required)
    let (response, page) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1?tab=discussion&\{coords}",
      alice,
    )
    assert_eq(response.code, 200)
    assert_true(page.contains("Optional for merge"))
    assert_true(page.contains("/alice/demo/pipelines/1"))
    let (_, conversation) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice,
    )
    assert_true(conversation.contains(">Protocol fixture / build</a>"))
    assert_true(
      conversation.contains("data-state=\"queued\" data-tone=\"pending\""),
    )
    assert_true(conversation.contains("#job-"))
  })
}

///|
async test "Conversation retains preparation failures without runs and checks actions use SHA anchors" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    ignore(@db_test.add_bob_to_alice(pool))
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/missing.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "missing-check",
        @gitops.branch_sha(dir, "master"),
        "change\n",
        preserve_files=true,
      ),
    )
    ignore(
      @collaboration.create_merge_request(
        pool, scope, dir, actor, "Missing workflow", "", "missing-check", "master",
        false,
      ),
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let (coords, posted) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/1"
    let (_, html) = @http_test.http_get_path_with_cookie(port, detail, alice)
    assert_true(html.contains("id=\"pr-checks\""))
    assert_true(html.contains(".github/workflows/missing.yml"))
    assert_true(html.contains("Required for merge"))
    assert_true(html.contains("role=\"alert\""))
    assert_true(html.contains("Refresh checks"))
    assert_true(html.contains("Approve and run checks"))
    assert_true(!html.contains("/pipelines/1"))
    assert_true(html.contains(">Checks</a>"))
    let csrf = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let (approved, _) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/approve-checks?tab=discussion&\{coords}",
      "csrf_token=\{csrf}&\{posted}",
      alice,
    )
    assert_eq(approved.code, 303)
    assert_eq(
      approved.headers.get("location"),
      Some(detail + "?tab=checks&\{coords}#pr-checks"),
    )
    let (_, contributor_page) = @http_test.http_get_path_with_cookie(
      port, detail, bob,
    )
    assert_true(!contributor_page.contains("Approve and run checks"))
  })
}

///|
async test "failed historical review preserves the reviewed range and decision in a reopened dialog" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let dir = "\{root}/alice/demo.git"
    let first = @test_support.merge_test_commit(
      dir,
      "review-history",
      @gitops.branch_sha(dir, "master"),
      "first\n",
    )
    ignore(
      @collaboration.create_merge_request(
        pool, scope, dir, actor, "Review recovery", "", "review-history", "master",
        false,
      ),
    )
    let (coords, posted) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/1"
    let (_, initial) = @http_test.http_get_path_with_cookie(port, detail, alice)
    let csrf = @http_test.extract_attr(
      initial, "name=\"csrf_token\"", "value=\"",
    )
    ignore(
      @test_support.merge_test_commit(dir, "review-history", first, "second\n"),
    )
    reconcile_direct_branch_change(pool, root, 1L)
    let (response, html) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/review?tab=changes&\{coords}",
      "csrf_token=\{csrf}&\{posted}&decision=approved&body=%3Cdraft%3E",
      alice,
    )
    assert_eq(response.code, 409)
    assert_true(html.contains("<dialog id=\"mr-review-form\""))
    assert_true(html.contains("data-review-reopen"))
    assert_true(html.contains("This comparison is no longer current."))
    assert_true(html.contains("&lt;draft&gt;</textarea>"))
    assert_true(html.contains("name=\"head_sha\" value=\""))
    assert_true(html.contains("value=\"approved\" selected"))
    assert_true(html.contains("disabled=\"\">Submit review"))
    assert_eq(
      response.headers.get("x-moonhub-recovery-location"),
      Some(detail + "?tab=changes&\{coords}"),
    )
  })
}

///|
test "required approvals text uses singular noun for count of one" {
  assert_eq(required_approvals_text(0L), "0 approvals required")
  assert_eq(required_approvals_text(1L), "1 approval required")
  assert_eq(required_approvals_text(2L), "2 approvals required")
}

///|
async test "branch protection groups checks with summary and renders singular or plural approvals" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 1L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/ci-check.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "release",
      Protect({
        approvals: 0L,
        checks: [],
        allow_self_approval: true,
        merge_queue: Clear,
      }),
    )
    let (response, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/settings/branches", alice,
    )
    assert_eq(response.code, 200)
    assert_true(html.contains("1 approval required"))
    assert_false(html.contains("1 approvals required"))
    assert_true(html.contains("0 approvals required"))
    assert_true(html.contains("class=\"mr-rule mr-branch-rule\""))
    let summary_start = html.find("<div class=\"mr-rule-summary\">").unwrap()
    let check_pos = html
      .find("<p class=\"path\">.github/workflows/ci-check.yml</p>")
      .unwrap()
    let actions_pos = html.find("<div class=\"mr-rule-actions\">").unwrap()
    assert_true(summary_start < check_pos)
    assert_true(check_pos < actions_pos)
  })
}
