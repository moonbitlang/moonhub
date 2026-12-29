///|
async test "failed review keeps its body and a missing branch leaves the pull request closed" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, _) => {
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
    let (_, form) = @web_testkit.http_get_path_with_cookie(
      port,
      base + "/new",
      alice,
    )
    let csrf = @web_testkit.extract_attr(
      form, "name=\"csrf_token\"", "value=\"",
    )
    let (created, _) = @web_testkit.http_post_path_with_cookie(
      port,
      base,
      "csrf_token=\{csrf}&title=Checks&source=feature&target=master",
      alice,
    )
    assert_eq(created.code, 303)
    let (_, posted) = review_fixture(pool, scope)
    let detail = created.headers.get("location").unwrap()
    let (empty_review, empty_page) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/review",
      "csrf_token=\{csrf}&decision=comment&body=+++",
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
    let (stale_review, review_page) = @web_testkit.http_post_path_with_cookie(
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
    let (closed, _) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/close",
      "csrf_token=\{csrf}&edit_version=\{before.edit_version}",
      alice,
    )
    assert_eq(closed.code, 303)
    let closed = @collaboration.require_merge_request(pool, scope, 1L)
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/feature"]))
    let fields = "csrf_token=\{csrf}&edit_version=\{closed.edit_version}"
    let (rejected, page) = @web_testkit.http_post_path_with_cookie(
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
    let (reopened, _) = @web_testkit.http_post_path_with_cookie(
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
async test "MR workflow settings and execution approval require current authorized CSRF forms" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, bob) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let owner = @identity.active_user_by_name(pool, "alice")
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(
      dir, @test_support.single_job_workflow,
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature",
        base,
        "HTTP checks\n",
        preserve_files=true,
      ),
    )
    ignore(@db_test.add_bob_to_alice(pool))
    let scope = @repository.repository_scope(pool, owner, repo)
    let settings = "/alice/demo/settings/branches"
    let (_, page) = @web_testkit.http_get_path_with_cookie(
      port, settings, alice,
    )
    let csrf = @web_testkit.extract_attr(
      page, "name=\"csrf_token\"", "value=\"",
    )
    let fields = "branch=master&approvals=0&allow_self_approval=on&checks=.github%2Fworkflows%2Fbuild.yml%3A%3Acheck%3A%3Acoverage"
    assert_eq(
      @web_testkit.http_post_path_with_cookie(port, settings, fields, alice).0.code,
      403,
    )
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        settings,
        "csrf_token=\{csrf}&\{fields}",
        alice,
      ).0.code,
      303,
    )
    assert_eq(
      @collaboration.required_merge_checks(pool, scope, "master").map(check => {
        check.selector()
      }),
      [".github/workflows/build.yml::check::coverage"],
    )
    let rules = @collaboration.branch_rules(pool, scope)
    assert_eq(rules.length(), 1)
    assert_true(rules[0].allow_self_approval)
    let (_, saved) = @web_testkit.http_get_path_with_cookie(
      port, settings, alice,
    )
    assert_true(saved.contains("Edit rule"))
    assert_true(
      saved.contains(".github/workflows/build.yml::check::coverage</textarea>"),
    )
    let (invalid_rule, rule_form) = @web_testkit.http_post_path_with_cookie(
      port,
      settings,
      "csrf_token=\{csrf}&branch=master&approvals=0&checks=ci%2Fbuild.yml",
      alice,
    )
    assert_eq(invalid_rule.code, 400)
    assert_true(rule_form.contains("required checks must be unique YAML paths"))
    assert_true(rule_form.contains("ci/build.yml</textarea>"))
    assert_true(rule_form.contains("<details class=\"mr-edit\" open=\"\">"))
    assert_eq(
      @collaboration.required_merge_checks(pool, scope, "master").map(check => {
        check.selector()
      }),
      [".github/workflows/build.yml::check::coverage"],
    )
    let (_, create_page) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/new", bob,
    )
    let member_csrf = @web_testkit.extract_attr(
      create_page, "name=\"csrf_token\"", "value=\"",
    )
    let (created, body) = @web_testkit.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests",
      "csrf_token=\{member_csrf}&title=Checks&source=feature&target=master",
      bob,
    )
    assert_eq(created.code, 303, msg=body)
    let (coords, posted) = review_fixture(pool, scope)
    let detail = "/alice/demo/merge-requests/1"
    let (_, member_page) = @web_testkit.http_get_path_with_cookie(
      port, detail, bob,
    )
    assert_true(member_page.contains("1 awaiting manager approval"))
    assert_false(member_page.contains(">Approve and run checks</button>"))
    assert_false(member_page.contains("Submit review"))
    let (_, review_page) = @web_testkit.http_get_path_with_cookie(
      port,
      detail + "?tab=changes",
      bob,
    )
    assert_true(
      review_page.contains("<option value=\"approved\">Approve</option>"),
    )
    assert_false(review_page.contains("Request changes</option>"))
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        detail + "/approve-checks",
        "csrf_token=\{member_csrf}&\{posted}",
        bob,
      ).0.code,
      403,
    )
    let (_, manager_page) = @web_testkit.http_get_path_with_cookie(
      port, detail, alice,
    )
    let manager_csrf = @web_testkit.extract_attr(
      manager_page, "name=\"csrf_token\"", "value=\"",
    )
    assert_true(manager_page.contains("Approve and run checks"))
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        detail + "/approve-checks",
        "\{posted}",
        alice,
      ).0.code,
      403,
    )
    let (blocked, current) = @web_testkit.http_post_path_with_cookie(
      port,
      detail + "/merge",
      "csrf_token=\{manager_csrf}&\{posted}",
      alice,
    )
    assert_eq(blocked.code, 400)
    assert_true(current.contains("role=\"alert\""))
    assert_true(current.contains(">Merge blocked</h3>"))
    assert_true(current.contains("aria-describedby=\"mr-merge-blocker\""))
    assert_true(current.contains("Waiting for required result"))
    assert_true(current.contains(">Waiting for required checks</h3>"))
    assert_true(current.contains("Approve and run checks"))
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        detail + "/approve-checks",
        "csrf_token=\{manager_csrf}&\{posted}",
        alice,
      ).0.code,
      303,
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let checks_url = detail + "?tab=discussion&\{coords}"
    let (_, queued) = @web_testkit.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_true(queued.contains("Queued"))
    assert_true(queued.contains("/alice/demo/pipelines/1"))
    let (_, run_page) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/pipelines/1", alice,
    )
    assert_true(run_page.contains("Pull request #1"))
    assert_true(
      run_page.contains(
        "/alice/demo/merge-requests/1?tab=checks&amp;\{escaped_coords(coords)}#pr-checks",
      ),
    )
    let run_url = "/alice/demo/pipelines/1"
    let run_csrf = @web_testkit.extract_attr(
      run_page, "name=\"csrf_token\"", "value=\"",
    )
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        run_url + "/cancel",
        "csrf_token=" + run_csrf,
        alice,
      ).0.code,
      303,
    )
    let rerun_path = run_url + "/rerun-for-mr"
    let rerun_label = ">Rerun check</button>"
    let saved_label = ">Rerun with saved runner images</button>"
    let (_, cancelled) = @web_testkit.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_false(cancelled.contains(rerun_label))
    assert_false(cancelled.contains(saved_label))
    assert_false(cancelled.contains("action=\"\{rerun_path}\""))
    {
      ignore(@db_test.succeed_first_run(pool))
      ignore(
        @db_test.seed_job_environment(
          pool, "{\"name\":\"old\",\"image\":\"old\",\"selector\":\"ubuntu-24.04\",\"architecture\":\"x64\",\"labels\":[]}",
        ),
      )
    }
    let (_, missing_image) = @web_testkit.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_false(missing_image.contains(rerun_label))
    assert_false(missing_image.contains(saved_label))
    assert_false(missing_image.contains("A saved runner image is unavailable."))
    assert_true(missing_image.contains("data-state=\"missing\""))
    assert_true(missing_image.contains("#job-"))
    let (_, rollup) = @web_testkit.http_get_path_with_cookie(
      port, detail, alice,
    )
    assert_true(
      rollup.contains(
        "Required result is missing: .github/workflows/build.yml :: check :: coverage",
      ),
    )
    assert_true(rollup.contains("1 missing"))
    assert_true(rollup.contains("class=\"mr-merge-checks\" open=\"\""))
    assert_true(rollup.contains("class=\"mr-merge-check-group\""))
    assert_true(rollup.contains(">Protocol fixture / coverage</span>"))
    assert_true(rollup.contains("data-state=\"missing\" data-tone=\"failed\""))
    assert_true(rollup.contains("#job-"))
    let ordinary = coords.split_once("&target_sha=").unwrap().0.to_owned()
    assert_true(
      rollup.contains("?tab=checks&amp;\{escaped_coords(ordinary)}#pr-checks"),
    )
    assert_false(rollup.contains(rerun_label))

    let coordinator = @runtime.Coordinator::new(pool)
    let provider = coordinator.create_provider(
      @identity.active_user_by_name(pool, "admin"),
      "vm",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [repo],
    )
    for (name, default_image) in [("old", false), ("new", true)] {
      let environment : Json = {
        "image": name,
        "selector": "ubuntu-24.04",
        "architecture": "x64",
      }
      ignore(
        @db_test.seed_provider_environment(
          pool,
          provider.id,
          name,
          environment.stringify(),
          default_image,
        ),
      )
    }
    let (_, with_options) = @web_testkit.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_false(with_options.contains("<summary>Rerun options</summary>"))
    assert_false(with_options.contains(saved_label))
    let (_, member_options) = @web_testkit.http_get_path_with_cookie(
      port, checks_url, bob,
    )
    assert_false(member_options.contains(rerun_label))
    assert_false(member_options.contains(saved_label))
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port, rerun_path, "merge_request=1", alice,
      ).0.code,
      403,
    )
    let (rerun, _) = @web_testkit.http_post_path_with_cookie(
      port,
      rerun_path,
      "csrf_token=\{manager_csrf}&merge_request=1",
      alice,
    )
    assert_eq(rerun.code, 303)
    assert_eq(rerun.headers.get("location"), Some(checks_url + "#pr-checks"))
    let (_, latest) = @web_testkit.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_true(latest.contains("/alice/demo/pipelines/2"))
    let second_run_url = "/alice/demo/pipelines/2"
    let (_, next_page) = @web_testkit.http_get_path_with_cookie(
      port, second_run_url, alice,
    )
    let next_csrf = @web_testkit.extract_attr(
      next_page, "name=\"csrf_token\"", "value=\"",
    )
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        second_run_url + "/cancel",
        "csrf_token=" + next_csrf,
        alice,
      ).0.code,
      303,
    )
    let previous_sha = @gitops.branch_sha(dir, "feature")
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/feature"]))
    let (missing_response, missing_body) = @web_testkit.http_post_path_with_cookie(
      port,
      run_url + "/rerun",
      "csrf_token=" + run_csrf,
      alice,
    )
    assert_eq(missing_response.code, 400)
    assert_true(missing_body.contains("data-run-url=\"\{run_url}\""))
    assert_true(
      missing_body.contains("The source or target branch is unavailable."),
    )
    let _ = @test_support.merge_test_commit(
      dir,
      "feature",
      previous_sha,
      "new version\n",
      preserve_files=true,
    )
    let (rerun_response, rerun_body) = @web_testkit.http_post_path_with_cookie(
      port,
      run_url + "/rerun",
      "csrf_token=" + run_csrf,
      alice,
    )
    assert_eq(rerun_response.code, 400)
    assert_true(rerun_body.contains("data-run-url=\"\{run_url}\""))
    assert_true(rerun_body.contains("role=\"alert\""))
    assert_true(rerun_body.contains("The source or target branch changed."))
    assert_true(
      rerun_body.contains("href=\"\{detail}\">View current pull request"),
    )
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        detail + "/approve-checks",
        "csrf_token=\{manager_csrf}&\{posted}",
        alice,
      ).0.code,
      409,
    )
    assert_true(
      @collaboration.refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
      ),
    )
    let (_, historical) = @web_testkit.http_get_path_with_cookie(
      port,
      detail + "?\{coords}",
      alice,
    )
    assert_true(historical.contains("Viewing a saved comparison"))
    assert_false(historical.contains(">Approve and run checks</button>"))
    assert_eq(
      @web_testkit.http_get_path_with_cookie(
        port, "/bob/demo/merge-requests/1", alice,
      ).0.code,
      404,
    )
    assert_eq(
      @web_testkit.http_post_path_with_cookie(
        port,
        settings,
        "csrf_token=\{csrf}&branch=master&approvals=0&checks=..%2Fsecret.yml",
        alice,
      ).0.code,
      400,
    )
    assert_eq(
      @collaboration.required_merge_checks(pool, scope, "master").map(check => {
        check.selector()
      }),
      [".github/workflows/build.yml::check::coverage"],
    )
  })
}

///|
async test "automatically discovered workflows appear as optional in the MR page" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, _) => {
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
    let (response, page) = @web_testkit.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1?tab=discussion&\{coords}",
      alice,
    )
    assert_eq(response.code, 200)
    assert_true(page.contains("Optional for merge"))
    assert_true(page.contains("/alice/demo/pipelines/1"))
    let (_, conversation) = @web_testkit.http_get_path_with_cookie(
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
  @web_testkit.with_repository_test_app((port, pool, root, alice, bob) => {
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
    let (_, html) = @web_testkit.http_get_path_with_cookie(port, detail, alice)
    assert_true(html.contains("id=\"pr-checks\""))
    assert_true(html.contains(".github/workflows/missing.yml"))
    assert_true(html.contains("Required for merge"))
    assert_true(html.contains("role=\"alert\""))
    assert_true(html.contains("Refresh checks"))
    assert_true(html.contains("Approve and run checks"))
    assert_true(!html.contains("/pipelines/1"))
    assert_true(html.contains(">Checks</a>"))
    let csrf = @web_testkit.extract_attr(
      html, "name=\"csrf_token\"", "value=\"",
    )
    let (approved, _) = @web_testkit.http_post_path_with_cookie(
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
    let (_, contributor_page) = @web_testkit.http_get_path_with_cookie(
      port, detail, bob,
    )
    assert_true(!contributor_page.contains("Approve and run checks"))
  })
}

///|
async test "failed historical review preserves the reviewed range and decision in a reopened dialog" {
  @web_testkit.with_repository_test_app((port, pool, root, alice, _) => {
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
    let (_, initial) = @web_testkit.http_get_path_with_cookie(
      port, detail, alice,
    )
    let csrf = @web_testkit.extract_attr(
      initial, "name=\"csrf_token\"", "value=\"",
    )
    ignore(
      @test_support.merge_test_commit(dir, "review-history", first, "second\n"),
    )
    reconcile_direct_branch_change(pool, root, 1L)
    let (response, html) = @web_testkit.http_post_path_with_cookie(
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
  @web_testkit.with_repository_test_app((port, pool, root, alice, _) => {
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
    let (response, html) = @web_testkit.http_get_path_with_cookie(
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
