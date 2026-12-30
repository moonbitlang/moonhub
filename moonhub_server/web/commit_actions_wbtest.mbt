///|
async test "repository home shows each workflow's latest run on the default branch HEAD" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let cookie = sessions.alice
    let outsider = sessions.bob
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let dir = repo.git_dir(root)
    let branch = "release/stable"
    let path = ".github/workflows/build.yml"
    let sha = @test_support.workflow_commit(
      dir,
      @test_support.single_job_workflow.replace_all(
        old="Protocol fixture",
        new="Build and test",
      ),
    )
    ignore(@gitops.run_git(dir, ["update-ref", "refs/heads/\{branch}", sha]))
    ignore(
      @gitops.run_git(dir, ["symbolic-ref", "HEAD", "refs/heads/\{branch}"]),
    )
    let first = @pipeline.create_run(pool, root, actor, repo, branch, path)
    let latest = @pipeline.create_run(pool, root, actor, repo, branch, path)
    let other = @pipeline.create_run(pool, root, actor, repo, "pipeline", path)
    {
      let _ = @db_test.fail_run(pool, first.id)
      let _ = @db_test.succeed_run(pool, latest.id)
      ignore(@db_test.seed_commit_run(pool, other.number.0 + 1L, latest.id))
    }
    let href = "/alice/demo/pipelines/\{latest.number}"
    for
      route in [
        "/alice/demo",
        "/alice/demo?rev=release%2Fstable",
        "/alice/demo?rev=HEAD",
        "/alice/demo/tree",
        "/alice/demo/tree/release/stable",
        "/alice/demo/tree/" + sha,
      ] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, route, cookie,
      )
      assert_eq(response.code, 200, msg=route + body)
      assert_true(body.contains("Actions · In progress · 1 of 2 passed"))
      assert_true(body.contains("Build and test</span>"))
      assert_true(
        body.contains("Lint &lt;nightly&gt;</span><span class=\"muted\">Queued"),
      )
      assert_true(body.contains("href=\"\{href}\""))
      assert_true(
        !body.contains("href=\"/alice/demo/pipelines/\{first.number}\""),
      )
      assert_true(
        !body.contains("href=\"/alice/demo/pipelines/\{other.number}\""),
      )
    }
    let (detail, detail_body) = @http_test.http_get_path_with_cookie(
      port, href, cookie,
    )
    assert_eq(detail.code, 200)
    assert_true(detail_body.contains("<span>Build and test</span>"))
    assert_true(detail_body.contains("data-run-summary"))
    for
      route in [
        "/alice/demo?rev=pipeline", "/alice/demo/tree/release/stable/.github",
      ] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, route, cookie,
      )
      assert_eq(response.code, 200, msg=route + body)
      assert_true(!body.contains("class=\"commit-actions\""), msg=route)
    }
    let (denied, denied_body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", outsider,
    )
    assert_eq(denied.code, 404)
    assert_true(!denied_body.contains("class=\"commit-actions\""))
    ignore(@gitops.run_git(dir, ["update-ref", "refs/tags/\{branch}", sha]))
    for rev in [branch, "refs/tags/\{branch}"] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo?rev=\{rev}",
        cookie,
      )
      assert_eq(response.code, 200)
      assert_false(body.contains("class=\"commit-actions\""), msg=rev)
    }
    // The default view still follows HEAD when a same-named tag points elsewhere.
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/tags/\{branch}", "master"]),
    )
    ignore(@db_test.publish_demo(pool))
    let (public_home, public_body) = @http_test.http_get_path(
      port, "/alice/demo",
    )
    assert_eq(public_home.code, 200)
    assert_true(!public_body.contains("class=\"commit-actions\""))
    let (signed_in, signed_in_body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", outsider,
    )
    assert_eq(signed_in.code, 200)
    assert_true(
      signed_in_body.contains("Actions · In progress · 1 of 2 passed"),
    )
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/heads/\{branch}", "master"]),
    )
    let (moved, moved_body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(moved.code, 200)
    assert_true(!moved_body.contains("class=\"commit-actions\""))
  })
}
