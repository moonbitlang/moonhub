///|
async test "release and manual workflow choices coexist and the release run snapshots the tagged commit and credentials scope" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let workflow = ".github/workflows/build.yml"
    let source =
      #|name: Publish
      #|run-name: Release ${{ github.event.release.tag_name }}
      #|on:
      #|  release:
      #|    types: [released]
      #|  workflow_dispatch:
      #|jobs:
      #|  publish:
      #|    if: github.ref == 'refs/tags/v1.2.3' && github.event.action == 'released'
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - id: publish
      #|        if: github.event_name == 'release'
      #|        env:
      #|          RELEASE_TAG: ${{ github.event.release.tag_name }}
      #|          CREDENTIALS: ${{ secrets.PUBLISH_TOKEN }}
      #|        run: test "$RELEASE_TAG" = v1.2.3
    let sha = @test_support.workflow_commit(dir, source)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", sha]))
    // Mirror the MoonBack repository: the default symbolic ref points at an
    // unborn main, while the live release branch is master.
    ignore(@gitops.merge_git(dir, ["symbolic-ref", "HEAD", "refs/heads/main"]))
    let (page, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/pipelines/new", cookie,
    )
    assert_eq(page.code, 200)
    assert_true(html.contains("name=\"branch\" value=\"master\""))
    assert_true(
      html.contains("<option value=\"" + workflow + "\" selected=\"\">Publish"),
    )
    assert_true(html.contains("All workflow jobs"))
    assert_false(html.contains("Unavailable workflows"))

    let scope = @repository.repository_scope(pool, actor, repo)
    let _ = @runtime.save_secret(
      pool,
      root,
      actor,
      scope,
      "PUBLISH_TOKEN",
      Some("fixture-credential"),
      "master",
      workflow,
      0L,
    )
    let write = @identity.create_access_token(
      pool, actor, "Release editor", "write", 1,
    )
    let execute = @identity.create_access_token(
      pool, actor, "Release executor", "execute", 1,
    )
    let route = "/repos/alice/demo/releases"
    let (created, draft) = @http_test.api_request(
      port,
      route,
      write,
      Some({ "tag_name": "v1.2.3", "draft": true }),
      prefix="/api/v3",
    )
    assert_eq(created, 201)
    assert_true(
      draft is { "target_commitish": String(target), .. } && target == sha,
    )
    assert_false(@pipeline.run_next_ref_event(pool, root))
    let draft_id = match draft {
      { "id": id, .. } => id.stringify()
      _ => fail("expected a draft release ID")
    }
    let release_route = route + "/" + draft_id
    // The tag may already exist, and newer branch commits are not the release source.
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/tags/v1.2.3", sha]))
    ignore(@test_support.merge_test_commit(dir, "master", sha, "New tip"))
    for _ in 0..<2 {
      let (status, published) = @http_test.api_request(
        port,
        release_route,
        execute,
        Some({ "draft": false }),
        verb=Patch,
        prefix="/api/v3",
      )
      assert_eq(status, 200)
      assert_true(published is { "draft": False, .. })
    }
    assert_false(@repository.pipeline_push_enabled(pool, actor, repo))
    assert_true(@pipeline.run_next_ref_event(pool, root))
    assert_false(@pipeline.run_next_ref_event(pool, root))
    let events = @runtime.list_trigger_events(pool, actor, repo)
    assert_eq(events.length(), 1)
    assert_eq(events[0].reference, "refs/tags/v1.2.3")
    assert_eq(events[0].error, "")
    assert_eq(events[0].runs.length(), 1)
    let run = events[0].runs[0]
    assert_eq(run.display_title, "Release v1.2.3")
    assert_eq(run.commit_sha, sha)
    assert_eq(run.source_branch, "master")
    assert_eq(run.workflow_source, source)
    assert_eq(run.context.unwrap().event_name, "release")
    assert_eq(run.context.unwrap().release_tag, Some("v1.2.3"))
    let (history, events_html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/pipelines?tab=events", cookie,
    )
    assert_eq(history.code, 200)
    assert_true(events_html.contains("<code>refs/tags/v1.2.3</code>"))
    assert_false(events_html.contains("View branch runs"))
    // Recover after a worker committed the run but had not finished the event.
    ignore(@db_test.ready_ref_events(pool))
    assert_true(@pipeline.run_next_ref_event(pool, root))
    assert_eq(@runtime.list_runs(pool, actor, repo).length(), 1)

    let c = @runtime.Coordinator::new(pool)
    c.cancel_run(actor, repo, run.number)
    let rerun = @pipeline.rerun_run(pool, root, actor, repo, run.number)
    assert_eq(rerun.commit_sha, sha)
    assert_eq(rerun.display_title, "Release v1.2.3")
    let provider = "c".repeat(64)
    let attempt = "d".repeat(64)
    let execution = "e".repeat(32)
    ignore(
      c.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "tagged-release",
        provider,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let assignment = c
      .claim(provider, {
        environments: None,
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "a".repeat(32),
        attempt_token: attempt,
        runner_os: None,
      })
      .unwrap()
    assert_eq(assignment.run_id, rerun.id.to_string())
    assert_eq(assignment.commit_sha, sha)
    assert_eq(assignment.job.context.reference, Some("refs/tags/v1.2.3"))
    assert_eq(assignment.job.context.event_name, Some("release"))
    assert_eq(
      assignment.job.event.get("action"),
      Some(Json::string("released")),
    )
    assert_true(
      assignment.job.event.get("release")
      is Some(
        {
          "tag_name": String("v1.2.3"),
          "target_commitish": String(pinned),
          "draft": False,
          "prerelease": False,
          ..
        },
      ) &&
      pinned == sha,
    )
    assert_false(
      ToJson::to_json(assignment).stringify().contains("fixture-credential"),
    )
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(c.start(id, attempt, 1, execution_id=execution))
    ignore(
      c.update_step(id, attempt, {
        version: 1,
        step_id: "publish",
        report: Running,
      }),
    )
    assert_eq(
      c.step_secrets(id, attempt, {
        version: 1,
        execution_id: execution,
        step_id: "publish",
      }).env.get("CREDENTIALS"),
      Some("fixture-credential"),
    )
  })
}
