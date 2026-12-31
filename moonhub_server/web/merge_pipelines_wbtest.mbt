///|
async test "MR workflow settings and execution approval require current authorized CSRF forms" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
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
    let (_, page) = @http_test.http_get_path_with_cookie(port, settings, alice)
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    let fields = "branch=master&approvals=0&allow_self_approval=on&checks=.github%2Fworkflows%2Fbuild.yml%3A%3Acheck%3A%3Acoverage"
    assert_eq(
      @http_test.http_post_path_with_cookie(port, settings, fields, alice).0.code,
      403,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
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
    let (_, saved) = @http_test.http_get_path_with_cookie(port, settings, alice)
    assert_true(saved.contains("Edit rule"))
    assert_true(
      saved.contains(".github/workflows/build.yml::check::coverage</textarea>"),
    )
    let (invalid_rule, rule_form) = @http_test.http_post_path_with_cookie(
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
    let (_, create_page) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/new", bob,
    )
    let member_csrf = @http_test.extract_attr(
      create_page, "name=\"csrf_token\"", "value=\"",
    )
    let (created, body) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests",
      "csrf_token=\{member_csrf}&title=Checks&source=feature&target=master",
      bob,
    )
    assert_eq(created.code, 303, msg=body)
    let reviewed = @collaboration.require_merge_request(pool, scope, 1L)
    let (coords, posted) = @repo_test.review_coords(
      @collaboration.current_comparison(reviewed),
      reviewed.check_generation,
    )
    let detail = "/alice/demo/merge-requests/1"
    let (_, member_page) = @http_test.http_get_path_with_cookie(
      port, detail, bob,
    )
    assert_true(member_page.contains("1 awaiting manager approval"))
    assert_false(member_page.contains(">Approve and run checks</button>"))
    assert_false(member_page.contains("Submit review"))
    let (_, review_page) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=changes",
      bob,
    )
    assert_true(
      review_page.contains("<option value=\"approved\">Approve</option>"),
    )
    assert_false(review_page.contains("Request changes</option>"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/approve-checks",
        "csrf_token=\{member_csrf}&\{posted}",
        bob,
      ).0.code,
      403,
    )
    let (_, manager_page) = @http_test.http_get_path_with_cookie(
      port, detail, alice,
    )
    let manager_csrf = @http_test.extract_attr(
      manager_page, "name=\"csrf_token\"", "value=\"",
    )
    assert_true(manager_page.contains("Approve and run checks"))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/approve-checks",
        "\{posted}",
        alice,
      ).0.code,
      403,
    )
    let (blocked, current) = @http_test.http_post_path_with_cookie(
      port,
      detail + "/merge",
      "csrf_token=\{manager_csrf}&\{posted}&edit_version=1",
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
      @http_test.http_post_path_with_cookie(
        port,
        detail + "/approve-checks",
        "csrf_token=\{manager_csrf}&\{posted}",
        alice,
      ).0.code,
      303,
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let checks_url = detail + "?tab=discussion&\{coords}"
    let (_, queued) = @http_test.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_true(queued.contains("Queued"))
    assert_true(queued.contains("/alice/demo/pipelines/1"))
    let (_, run_page) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/pipelines/1", alice,
    )
    assert_true(run_page.contains("Pull request #1"))
    assert_true(
      run_page.contains(
        "/alice/demo/merge-requests/1?tab=checks&amp;\{@repo_test.escaped_coords(coords)}#pr-checks",
      ),
    )
    let run_url = "/alice/demo/pipelines/1"
    let run_csrf = @http_test.extract_attr(
      run_page, "name=\"csrf_token\"", "value=\"",
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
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
    let (_, cancelled) = @http_test.http_get_path_with_cookie(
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
    let (_, missing_image) = @http_test.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_false(missing_image.contains(rerun_label))
    assert_false(missing_image.contains(saved_label))
    assert_false(missing_image.contains("A saved runner image is unavailable."))
    assert_true(missing_image.contains("data-state=\"missing\""))
    assert_true(missing_image.contains("#job-"))
    let (_, rollup) = @http_test.http_get_path_with_cookie(port, detail, alice)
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
      rollup.contains(
        "?tab=checks&amp;\{@repo_test.escaped_coords(ordinary)}#pr-checks",
      ),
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
    let (_, with_options) = @http_test.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_false(with_options.contains("<summary>Rerun options</summary>"))
    assert_false(with_options.contains(saved_label))
    let (_, member_options) = @http_test.http_get_path_with_cookie(
      port, checks_url, bob,
    )
    assert_false(member_options.contains(rerun_label))
    assert_false(member_options.contains(saved_label))
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port, rerun_path, "merge_request=1", alice,
      ).0.code,
      403,
    )
    let (rerun, _) = @http_test.http_post_path_with_cookie(
      port,
      rerun_path,
      "csrf_token=\{manager_csrf}&merge_request=1",
      alice,
    )
    assert_eq(rerun.code, 303)
    assert_eq(rerun.headers.get("location"), Some(checks_url + "#pr-checks"))
    let (_, latest) = @http_test.http_get_path_with_cookie(
      port, checks_url, alice,
    )
    assert_true(latest.contains("/alice/demo/pipelines/2"))
    let second_run_url = "/alice/demo/pipelines/2"
    let (_, next_page) = @http_test.http_get_path_with_cookie(
      port, second_run_url, alice,
    )
    let next_csrf = @http_test.extract_attr(
      next_page, "name=\"csrf_token\"", "value=\"",
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        second_run_url + "/cancel",
        "csrf_token=" + next_csrf,
        alice,
      ).0.code,
      303,
    )
    let previous_sha = @gitops.branch_sha(dir, "feature")
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/feature"]))
    let (missing_response, missing_body) = @http_test.http_post_path_with_cookie(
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
    let (rerun_response, rerun_body) = @http_test.http_post_path_with_cookie(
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
      @http_test.http_post_path_with_cookie(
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
    let (_, historical) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?\{coords}",
      alice,
    )
    assert_true(historical.contains("Viewing a saved comparison"))
    assert_false(historical.contains(">Approve and run checks</button>"))
    assert_eq(
      @http_test.http_get_path_with_cookie(
        port, "/bob/demo/merge-requests/1", alice,
      ).0.code,
      404,
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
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
