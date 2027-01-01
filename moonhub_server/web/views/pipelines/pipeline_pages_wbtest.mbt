///|
async test "pipeline pages list runs, show jobs, and cancel with CSRF" {
  @test_support.with_git_test_repo((root, _) => {
    @page_test.with_test_app(
      pipeline_module,
      (port, pool, sessions) => {
        let alice = sessions.alice
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        ignore(
          @test_support.workflow_commit(
            repo.git_dir(root),
            @test_support.single_job_workflow,
          ),
        )
        let run = @pipeline.create_run(
          pool,
          root,
          @identity.active_user_by_name(pool, "alice"),
          repo,
          "pipeline",
          ".github/workflows/build.yml",
        )
        let (list_response, list_body) = @http_test.http_get_path_with_cookie(
          port, "/alice/demo/pipelines", alice,
        )
        assert_eq(list_response.code, 200)
        assert_true(list_body.contains("Actions"))
        assert_true(list_body.contains("/alice/demo/pipelines/1"))
        let (detail_response, detail_body) = @http_test.http_get_path_with_cookie(
          port, "/alice/demo/pipelines/1", alice,
        )
        assert_eq(detail_response.code, 200)
        assert_true(detail_body.contains("Protocol fixture"))
        assert_true(detail_body.contains("build"))
        assert_true(detail_body.contains("name=\"csrf_token\""))
        let csrf = @http_test.extract_attr(
          detail_body, "name=\"csrf_token\"", "value=\"",
        )
        let (cancel_response, _) = @http_test.http_post_path_with_cookie(
          port,
          "/alice/demo/pipelines/1/cancel",
          "csrf_token=" + csrf,
          alice,
        )
        assert_eq(cancel_response.code, 303)
        let conclusion = @runtime.get_run(
            pool,
            @identity.active_user_by_name(pool, "alice"),
            repo,
            run.number,
          ).state
        assert_true(conclusion is Completed(Cancelled))
      },
      repo_root=root,
    )
  })
}

///|
async test "site admins can create, pause, and revoke pipeline providers" {
  @page_test.with_test_app(pipeline_module, (port, pool, sessions) => {
    let admin_cookie = sessions.admin
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/pipelines/providers", admin_cookie,
    )
    assert_eq(response.code, 200)
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let (created_response, created_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/admin/pipelines/providers",
      "csrf_token=" +
      csrf +
      "&name=web-provider&labels=self-hosted%2Clinux&repositories=alice%2Fdemo",
      admin_cookie,
    )
    assert_eq(created_response.code, 200)
    assert_true(created_body.contains("Provider created"))
    assert_true(created_body.contains("web-provider"))
    let provider = @runtime.Coordinator::new(pool).list_providers(
        @identity.active_user_by_name(pool, "admin"),
      )[0]
    let (paused_response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/admin/pipelines/providers/" + provider.id.to_string() + "/pause",
      "csrf_token=" + csrf + "&paused=1",
      admin_cookie,
    )
    assert_eq(paused_response.code, 303)
    assert_true(
      @runtime.Coordinator::new(pool).list_providers(
        @identity.active_user_by_name(pool, "admin"),
      )[0].paused,
    )
    let (revoked_response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/admin/pipelines/providers/" + provider.id.to_string() + "/revoke",
      "csrf_token=" + csrf,
      admin_cookie,
    )
    assert_eq(revoked_response.code, 303)
    assert_true(
      @runtime.Coordinator::new(pool).list_providers(
        @identity.active_user_by_name(pool, "admin"),
      )[0].revoked,
    )
    ignore(
      @runtime.Coordinator::new(pool).create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "active-provider",
        "b".repeat(64),
        ["self-hosted", "linux"],
        [],
        scope=@runtime.ProviderScope::parse("all"),
      ),
    )
    let (listed_response, listed_body) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/pipelines/providers", admin_cookie,
    )
    assert_eq(listed_response.code, 200)
    assert_true(
      listed_body.contains(
        "<details class=\"secondary-details revoked-provider-history\"><summary>Revoked providers (1)</summary>",
      ),
    )
    assert_true(listed_body.contains("web-provider"))
    assert_true(!listed_body.contains("aria-label=\"Configure web-provider\""))
    assert_true(
      listed_body.contains("aria-label=\"Configure active-provider\""),
    )
  })
}

///|
test "run durations distinguish live elapsed time from missing historical finish times" {
  assert_eq(pipeline_duration(None, None, 5000L, false), "—")
  assert_eq(pipeline_duration(Some(1000L), None, 5000L, false), "4s")
  assert_eq(pipeline_duration(Some(1000L), None, 5000L, true), "—")
  assert_eq(pipeline_duration(Some(1000L), Some(62500L), 90000L, true), "1m 1s")
  assert_eq(pipeline_duration(Some(5000L), Some(1000L), 90000L, true), "0s")
}

///|
async test "pipeline runs sidebar excludes the 51st pagination lookahead run" {
  @test_support.with_git_test_repo((root, _) => {
    @page_test.with_test_app(
      pipeline_module,
      (port, pool, sessions) => {
        let alice = sessions.alice
        let actor = @identity.active_user_by_name(pool, "alice")
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        ignore(
          @test_support.workflow_commit(
            repo.git_dir(root),
            @test_support.single_job_workflow,
            include_verify=true,
          ),
        )
        // Oldest run (#1) belongs to verify.yml; newest 50 runs (#2..#51) belong to build.yml.
        ignore(
          @pipeline.create_run(
            pool, root, actor, repo, "pipeline", ".github/workflows/verify.yml",
          ),
        )
        for _ in 0..<50 {
          ignore(
            @pipeline.create_run(
              pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
            ),
          )
        }
        let (page1_res, page1) = @http_test.http_get_path_with_cookie(
          port, "/alice/demo/pipelines", alice,
        )
        assert_eq(page1_res.code, 200)
        assert_true(page1.contains("Older runs"))
        assert_true(page1.contains("/alice/demo/pipelines/51"))
        assert_true(page1.contains("/alice/demo/pipelines/2"))
        assert_false(page1.contains("/alice/demo/pipelines/1\""))
        assert_true(page1.contains("workflow=.github/workflows/build.yml"))
        assert_false(page1.contains("workflow=.github/workflows/verify.yml"))
        let (page2_res, page2) = @http_test.http_get_path_with_cookie(
          port, "/alice/demo/pipelines?tab=runs&page=2", alice,
        )
        assert_eq(page2_res.code, 200)
        assert_true(page2.contains("Newer runs"))
        assert_false(page2.contains("Older runs"))
        assert_true(page2.contains("/alice/demo/pipelines/1\""))
        assert_true(page2.contains("workflow=.github/workflows/verify.yml"))
        assert_false(page2.contains("workflow=.github/workflows/build.yml"))
      },
      repo_root=root,
    )
  })
}
