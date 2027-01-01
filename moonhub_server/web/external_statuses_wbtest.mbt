///|
async test "external commit status gate requires exact App identity, status name, and pinned candidate SHA" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head1 = @test_support.merge_test_commit(
      dir, "feature-ext", base, "first external status commit\n",
    )

    // 1. Register two external status Apps: one via Web UI form, one via domain.
    let (settings_res, settings_html) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/settings/branches",
      sessions.alice,
    )
    assert_eq(settings_res.code, 200)
    assert_true(settings_html.contains("External status Apps"))
    let csrf = @http_test.extract_attr(
      settings_html, "action=\"/alice/demo/settings/branches/apps\"", "value=\"",
    )
    let (create_app_res, create_app_html) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/settings/branches/apps",
      "csrf_token=\{csrf}&slug=web-bot&name=Web+Bot",
      sessions.alice,
    )
    assert_eq(create_app_res.code, 201)
    assert_true(create_app_html.contains("Web Bot"))
    assert_true(create_app_html.contains("mha_"))

    let ci_bot = @collaboration.create_status_app(
      pool, scope, actor, "ci-bot", "CI Bot",
    )
    let other_bot = @collaboration.create_status_app(
      pool, scope, actor, "other-bot", "Other Bot",
    )
    assert_true(ci_bot.token.has_prefix("mha_"))

    // 2. Reject unknown external status App in branch protection rule.
    try
      @collaboration.save_branch_rule(
        pool,
        scope,
        dir,
        actor,
        "master",
        Protect({
          approvals: 0L,
          checks: [@collaboration.parse_required_check("app::missing-bot::ci")],
          allow_self_approval: false,
          merge_queue: Clear,
        }),
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("unknown or revoked"))
      err => raise err
    } noraise {
      _ => fail("expected unknown status App to be rejected")
    }

    // 3. Configure branch protection requiring app::ci-bot::external/build.
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check("app::ci-bot::external/build"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    let saved_rules = @collaboration.branch_rules(pool, scope)
    assert_eq(saved_rules.length(), 1)
    assert_eq(saved_rules[0].checks, [
      @v1.RequiredCheck::Status("ci-bot", "external/build"),
    ])

    // 4. Create an MR and pin its merge candidate SHA (cand1).
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "External status PR", "verify gate", "feature-ext",
      "master", false,
    )
    ignore(@pipeline.run_next_merge_check(pool, root))
    let (pinned_mr, _, readiness0) = @collaboration.observe_merge_checks(
      pool,
      actor,
      scope,
      mr.number,
    )
    let cand1 = pinned_mr.test_merge_sha.unwrap()
    assert_not_eq(cand1, head1)
    match readiness0 {
      Waiting(code="checks_pending", message~) => {
        assert_true(message.contains("external/build"))
        assert_true(message.contains("CI Bot (ci-bot)"))
      }
      _ => fail("expected Waiting for CI Bot")
    }

    // 5. Another App posts a matching status name with success on cand1 -> MUST NOT satisfy gate!
    let (st_other, body_other) = @http_test.api_request(
      port,
      "/repos/alice/demo/statuses/" + cand1,
      other_bot.token,
      Some({
        "state": "success",
        "context": "external/build",
        "description": "Passed in Other Bot",
        "target_url": "https://other.example.test/runs/1",
      }),
      verb=Post,
      prefix="/api/v3",
    )
    assert_eq(st_other, 201)
    assert_true(body_other.stringify().contains("\"slug\":\"other-bot\""))

    let (_, _, readiness_wrong_app) = @collaboration.observe_merge_checks(
      pool,
      actor,
      scope,
      mr.number,
    )
    match readiness_wrong_app {
      Waiting(code="checks_pending", message~) => {
        assert_true(message.contains("CI Bot (ci-bot)"))
        assert_true(message.contains("Other Bot (other-bot)"))
      }
      _ => fail("expected Waiting naming expected and wrong source")
    }

    // 6. Verify the MR Checks web page shows which source the gate is waiting for.
    let (page_res, page_html) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/\{mr.number}?tab=checks",
      sessions.alice,
    )
    assert_eq(page_res.code, 200)
    assert_true(page_html.contains("external/build"))
    assert_true(page_html.contains("waiting for source CI Bot (ci-bot)"))
    assert_true(page_html.contains("Other Bot (other-bot)"))

    // 7. Chosen App posts success on head1 (not pinned candidate cand1) -> MUST NOT satisfy gate!
    let (st_old_sha, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/statuses/" + head1,
      ci_bot.token,
      Some({ "state": "success", "context": "external/build" }),
      verb=Post,
      prefix="/api/v3",
    )
    assert_eq(st_old_sha, 201)
    let (_, _, readiness_wrong_sha) = @collaboration.observe_merge_checks(
      pool,
      actor,
      scope,
      mr.number,
    )
    assert_true(readiness_wrong_sha is Waiting(code="checks_pending", ..))

    // 8. Chosen App posts failure on cand1 -> gate becomes Blocked.
    let (st_fail, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/statuses/" + cand1,
      ci_bot.token,
      Some({
        "state": "failure",
        "context": "external/build",
        "description": "Unit tests failed",
      }),
      verb=Post,
      prefix="/api/v3",
    )
    assert_eq(st_fail, 201)
    let (_, _, readiness_failed) = @collaboration.observe_merge_checks(
      pool,
      actor,
      scope,
      mr.number,
    )
    match readiness_failed {
      Blocked(code="checks_failed", message~) => {
        assert_true(message.contains("CI Bot (ci-bot)"))
        assert_true(message.contains("failure"))
      }
      _ => fail("expected Blocked on failure")
    }

    // 9. Chosen App updates to success on cand1 -> gate becomes Ready!
    let (st_ok, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/statuses/" + cand1,
      ci_bot.token,
      Some({
        "state": "success",
        "context": "external/build",
        "description": "All green",
        "target_url": "https://ci.example.test/runs/42",
      }),
      verb=Post,
      prefix="/api/v3",
    )
    assert_eq(st_ok, 201)
    let (_, _, readiness_ok) = @collaboration.observe_merge_checks(
      pool,
      actor,
      scope,
      mr.number,
    )
    assert_true(readiness_ok is Ready)

    // Verify GET /commits/:sha/status returns both Apps cleanly.
    let (get_st, get_body) = @http_test.api_request(
      port,
      "/repos/alice/demo/commits/" + cand1 + "/status",
      ci_bot.token,
      None,
      verb=Get,
      prefix="/api/v3",
    )
    assert_eq(get_st, 200)
    let get_str = get_body.stringify()
    assert_true(get_str.contains("\"state\":\"success\""))
    assert_true(get_str.contains("\"slug\":\"ci-bot\""))
    assert_true(get_str.contains("\"slug\":\"other-bot\""))

    // 10. Push a fresh commit to feature-ext -> old candidate cand1 success must NOT carry over!
    ignore(
      @test_support.merge_test_commit(
        dir, "feature-ext", head1, "second external status commit\n",
      ),
    )
    ignore(@collaboration.refresh_merge_request(pool, scope, dir, pinned_mr))
    ignore(@pipeline.run_next_merge_check(pool, root))
    let (mr2, _, readiness_new_cand) = @collaboration.observe_merge_checks(
      pool,
      actor,
      scope,
      mr.number,
    )
    let cand2 = mr2.test_merge_sha.unwrap()
    assert_not_eq(cand2, cand1)
    assert_true(readiness_new_cand is Waiting(code="checks_pending", ..))

    // 11. Revoke ci-bot and confirm its token is immediately rejected with 401.
    ignore(@collaboration.revoke_status_app(pool, scope, actor, ci_bot.app.id))
    let (st_revoked, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/statuses/" + cand2,
      ci_bot.token,
      Some({ "state": "success", "context": "external/build" }),
      verb=Post,
      prefix="/api/v3",
    )
    assert_eq(st_revoked, 401)
  })
}
