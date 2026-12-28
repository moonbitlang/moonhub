///|
async test "serves slash branches and tags in repository URLs" {
  @test_support.with_git_test_repo(async fn(root, git_dir) {
    let branch = "yuxiang/regex-states-overflow-fallback"
    let commit = @gitops.branch_sha(git_dir, "master")
    let head = @test_support.merge_test_commit(
      git_dir,
      branch,
      commit,
      "Branch only",
      preserve_files=true,
    )
    ignore(
      @gitops.run_git(git_dir, ["update-ref", "refs/tags/release", "master"]),
    )
    let release = @test_support.merge_test_commit(
      git_dir,
      "release/v1",
      commit,
      "Release only",
      preserve_files=true,
    )
    ignore(
      @gitops.run_git(git_dir, ["update-ref", "refs/tags/releases/v2", release]),
    )
    ignore(
      @gitops.merge_git(git_dir, [
        "tag", "-a", "releases/stable", "-m", "Stable", release,
      ]),
    )
    @async.with_task_group(group => {
      let app = @moonback.App(
        @web_testkit.browser_app_module,
        config=@web_testkit.test_app_config(group, repo_root=root),
      )
      defer app.close()
      let server = @moonback.listen(port=0)
      let task = group.spawn(() => app.serve(server))
      defer task.cancel()
      let port = server.addr.port()
      for
        rev in [
          branch, "release/v1", "releases/v2", "refs/tags/releases/stable", "master",
          "HEAD", commit,
        ] {
        let (response, body) = @web_testkit.http_get_path(
          port,
          "/alice/demo/blob/\{rev}/src/main.mbt",
        )
        assert_eq(response.code, 200, msg=body)
        assert_true(
          body.contains(
            "<span data-file-name=\"\" hidden=\"\">src/main.mbt</span>",
          ),
        )
        assert_true(body.contains("println(\"hi\")"))
        let (response, body) = @web_testkit.http_get_path(
          port,
          "/alice/demo/tree/\{rev}",
        )
        assert_eq(response.code, 200, msg=body)
        assert_true(body.contains("/alice/demo/tree/\{rev}/src"))
        let (response, body) = @web_testkit.http_get_path(
          port,
          "/alice/demo/tree/\{rev}/src",
        )
        assert_eq(response.code, 200, msg=body)
        assert_true(body.contains("/alice/demo/blob/\{rev}/src/main.mbt"))
      }
      let (response, body) = @web_testkit.http_get_path(
        port,
        "/alice/demo?rev=\{branch}",
      )
      assert_eq(response.code, 200, msg=body)
      assert_true(body.contains("/alice/demo/blob/\{branch}/README.md"))
      for
        (rev, label, tip) in [
          (branch, "Branch: \{branch}", head),
          ("refs/tags/releases/v2", "Tag: releases/v2", release),
          ("refs/tags/releases/stable", "Tag: releases/stable", release),
          (release, release, release),
          (head, head, head),
        ] {
        let (response, body) = @web_testkit.http_get_path(
          port,
          "/alice/demo/commits?rev=\{rev}&page=2",
        )
        assert_eq(response.code, 200, msg=body)
        let history = body.split_once("<h2>Commits</h2>").unwrap().1
        assert_true(history.has_prefix("<details class=\"branch-picker\""))
        assert_true(history.contains("</span>\{label}</summary>"))
        assert_true(
          body.contains(
            "href=\"/alice/demo/commits?rev=\{branch}\">Branch: \{branch}</a>",
          ),
        )
        for tag in ["releases/v2", "releases/stable"] {
          assert_true(
            body.contains(
              "href=\"/alice/demo/commits?rev=refs/tags/\{tag}\">Tag: \{tag}</a>",
            ),
          )
        }
        assert_false(body.contains("file-finder"))
        assert_false(history.contains("repo-clone"))
        assert_true(body.contains("initial fixture commit"))
        assert_true(body.contains("href=\"/alice/demo/commit/\{tip}\""))
        assert_eq(body.contains("Branch only"), tip == head)
        assert_eq(body.contains("Release only"), tip == release)
      }
      let (response, _) = @web_testkit.http_get_path(
        port, "/alice/demo?rev=missing/branch",
      )
      assert_eq(response.code, 404)
      let (response, _) = @web_testkit.http_get_path(
        port,
        "/alice/demo/blob/\{branch}/missing.mbt",
      )
      assert_eq(response.code, 404)
      let (response, _) = @web_testkit.http_get_path(
        port,
        "/alice/demo/blob/\{branch}",
      )
      assert_eq(response.code, 404)
      let (response, _) = @web_testkit.http_get_path(
        port,
        "/alice/demo/blob/\{branch}/../README.md",
      )
      assert_eq(response.code, 400)
      let (response, _) = @web_testkit.http_get_path(
        port, "/alice/demo/blob/releases/v20/src/main.mbt",
      )
      assert_eq(response.code, 404)
      ignore(
        @gitops.run_git(git_dir, [
          "symbolic-ref",
          "HEAD",
          "refs/heads/\{branch}",
        ]),
      )
      let (response, body) = @web_testkit.http_get_path(port, "/alice/demo")
      assert_eq(response.code, 200, msg=body)
      assert_true(body.contains("/alice/demo/blob/\{branch}/README.md"))
    })
  })
}

///|
async test "invalid route params return bad request" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      @web_testkit.browser_app_module,
      config=@web_testkit.test_app_config(group),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.addr.port()
    let (response, body) = @web_testkit.http_get_path(
      port, "/alice/demo/tree/.",
    )
    assert_eq(response.code, 400)
    assert_true(body.contains("invalid revision"))
  })
}

///|
async test "missing repositories return not found" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      @web_testkit.browser_app_module,
      config=@web_testkit.test_app_config(group),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.addr.port()
    let (response, body) = @web_testkit.http_get_path(port, "/alice/missing")
    assert_eq(response.code, 404)
    assert_true(body.contains("repository not found"))
  })
}

///|
async test "missing git resources return not found" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      @web_testkit.browser_app_module,
      config=@web_testkit.test_app_config(group),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.addr.port()
    let (blob_response, blob_body) = @web_testkit.http_get_path(
      port, "/alice/demo/blob/master/missing.mbt",
    )
    assert_eq(blob_response.code, 404)
    assert_true(blob_body.contains("file not found"))
    let (tree_response, tree_body) = @web_testkit.http_get_path(
      port, "/alice/demo/tree/master/missing",
    )
    assert_eq(tree_response.code, 404)
    assert_true(tree_body.contains("tree not found"))
    let (commit_response, commit_body) = @web_testkit.http_get_path(
      port, "/alice/demo/commit/not-a-real-commit",
    )
    assert_eq(commit_response.code, 404)
    assert_true(commit_body.contains("commit not found"))
  })
}

///|
async test "blob page includes rich file custom element" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      @web_testkit.browser_app_module,
      config=@web_testkit.test_app_config(group),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.addr.port()
    let html = @web_testkit.rendered_blob_page(port)
    assert_true(html.contains("println(\"hi\")"))
    assert_true(html.contains("<moonhub-file-view>"))
    assert_true(
      html.contains("<span data-file-name=\"\" hidden=\"\">src/main.mbt</span>"),
    )
    assert_true(html.contains("<pre data-file-content=\"\">"))
  })
}

///|
async test "commit page includes rich diff custom element" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      @web_testkit.browser_app_module,
      config=@web_testkit.test_app_config(group),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.addr.port()
    let html = @web_testkit.rendered_commit_page(port)
    assert_true(html.contains("<moonhub-commit-diff>"))
    assert_true(html.contains("<pre data-patch=\"\">diff --git "))
    assert_true(html.contains("files changed"))
  })
}
