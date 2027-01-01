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

///|
async test "default-branch workflows remain discoverable in the Pipelines sidebar before any runs" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let manual_wf =
      #|name: Manual Release
      #|on: workflow_dispatch
      #|jobs:
      #|  release:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - run: echo release
    let ci_wf =
      #|name: Continuous Integration
      #|on: workflow_dispatch
      #|jobs:
      #|  test:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - run: echo test
    let manual_blob = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input=manual_wf,
      )
      .trim()
      .to_owned()
    let ci_blob = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input=ci_wf,
      )
      .trim()
      .to_owned()
    let wf_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{ci_blob}\tci.yml\n100644 blob \{manual_blob}\tmanual.yml\n",
      )
      .trim()
      .to_owned()
    let gh_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{wf_tree}\tworkflows\n",
      )
      .trim()
      .to_owned()
    let root_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{gh_tree}\t.github\n",
      )
      .trim()
      .to_owned()
    let commit = @gitops.merge_git(git_dir, [
        "commit-tree", root_tree, "-m", "Add default-branch workflows",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/master", commit]),
    )
    @page_test.with_test_app(
      pipeline_module,
      (port, pool, sessions) => {
        ignore(@db_test.add_bob_to_alice(pool))
        let bob = sessions.bob
        let (list_res, list_body) = @http_test.http_get_path_with_cookie(
          port, "/alice/demo/pipelines", bob,
        )
        assert_eq(list_res.code, 200)
        assert_true(list_body.contains("No pipeline runs yet"))
        assert_true(list_body.contains("View trigger events"))
        assert_true(list_body.contains("?tab=events"))
        assert_true(list_body.contains("Manual Release"))
        assert_true(list_body.contains("Continuous Integration"))
        assert_true(list_body.contains("workflow=.github/workflows/manual.yml"))
        assert_true(list_body.contains("workflow=.github/workflows/ci.yml"))

        let (filtered_res, filtered_body) = @http_test.http_get_path_with_cookie(
          port, "/alice/demo/pipelines?tab=runs&workflow=.github/workflows/manual.yml",
          bob,
        )
        assert_eq(filtered_res.code, 200)
        assert_true(filtered_body.contains("No matching runs"))
        assert_false(filtered_body.contains("View trigger events"))
        assert_true(filtered_body.contains("Manual Release"))
        assert_true(filtered_body.contains("Continuous Integration"))
        assert_true(filtered_body.contains("All workflows"))
      },
      repo_root=root,
    )
  })
}

///|
async test "trigger events explain why a push produced no pipeline run" {
  @test_support.with_git_test_repo((root, git_dir) => {
    let wf =
      #|name: Branch and Path CI
      #|on:
      #|  push:
      #|    branches: [main]
      #|    paths: [src/**]
      #|jobs:
      #|  check:
      #|    runs-on: [self-hosted]
      #|    steps:
      #|      - run: echo ok
      #|
    let base_sha = @test_support.workflow_commit(git_dir, wf)
    let docs_blob = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="docs only\n",
      )
      .trim()
      .to_owned()
    let gh_tree = @gitops.merge_git(git_dir, [
        "rev-parse",
        "\{base_sha}:.github",
      ])
      .trim()
      .to_owned()
    let docs_only_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{gh_tree}\t.github\n100644 blob \{docs_blob}\tREADME.md\n",
      )
      .trim()
      .to_owned()
    let docs_sha = @gitops.merge_git(git_dir, [
        "commit-tree", docs_only_tree, "-p", base_sha, "-m", "Docs only",
      ])
      .trim()
      .to_owned()
    @page_test.with_test_app(
      pipeline_module,
      (port, pool, sessions) => {
        let alice = @identity.active_user_by_name(pool, "alice")
        let repo : @domain.RepoId = { owner: "alice", name: "demo", }
        @repository.set_pipeline_push_enabled(pool, root, alice, repo, true)
        // 1. Push to excluded branch 'feature'
        @repository.record_received_transaction(
          pool,
          alice,
          repo,
          "1".repeat(32),
          "prepared",
          "\{"0".repeat(40)} \{base_sha} refs/heads/feature",
        )
        ignore(
          @gitops.merge_git(git_dir, [
            "update-ref", "refs/heads/feature", base_sha,
          ]),
        )
        assert_true(@pipeline.run_next_ref_event(pool, root))
        // 2. Push to matching branch 'main' touching only excluded path README.md
        @repository.record_received_transaction(
          pool,
          alice,
          repo,
          "2".repeat(32),
          "prepared",
          "\{base_sha} \{docs_sha} refs/heads/main",
        )
        ignore(
          @gitops.merge_git(git_dir, ["update-ref", "refs/heads/main", docs_sha]),
        )
        assert_true(@pipeline.run_next_ref_event(pool, root))
        let (events_res, events_html) = @http_test.http_get_path_with_cookie(
          port,
          "/alice/demo/pipelines?tab=events",
          sessions.alice,
        )
        assert_eq(events_res.code, 200)
        assert_true(
          events_html.contains(
            "excluded by branch/tag filters for branch 'feature'",
          ),
        )
        assert_true(
          events_html.contains("excluded by path filters for the changed files"),
        )
        assert_true(
          events_html.contains("repository owner or team administrator"),
        )
      },
      repo_root=root,
    )
  })
}
