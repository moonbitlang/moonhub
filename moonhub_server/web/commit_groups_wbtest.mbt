///|
async test "PR commit groups show only subjects with UTC committer dates and scoped actions" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let cookie = sessions.alice
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let dir = "\{root}/alice/demo.git"
    let base = @gitops.branch_sha(dir, "master")
    let tree = @gitops.merge_git(dir, ["rev-parse", "\{base}^{tree}"])
      .trim()
      .to_owned()
    let mut parent = base
    let commits : Array[String] = []
    for
      index, date in [
        "1704153599 -0800", "1704153600 +0800", "1609459200 +0000",
      ] {
      let body = if index == 0 {
        "<script>body & text</script>\n"
      } else if index == 1 {
        "文".repeat(6000)
      } else {
        ""
      }
      let committer = if index == 2 { "Alex Chen" } else { "Committer" }
      parent = @gitops.merge_git(
          dir,
          ["hash-object", "-t", "commit", "-w", "--stdin"],
          input="tree \{tree}\nparent \{parent}\nauthor Alex Chen <alex@example.invalid> 946684800 +0900\ncommitter \{committer} <commit@example.invalid> \{date}\n\nSubject \{index}\n\n\{body}",
        )
        .trim()
        .to_owned()
      commits.push(parent)
    }
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/ux", parent]))
    ignore(
      @collaboration.create_merge_request(
        pool, scope, dir, actor, "Commit groups", "", "ux", "master", false,
      ),
    )
    let reviewed = @collaboration.require_merge_request(pool, scope, 1L)
    let (coords, _) = @repo_test.review_coords(
      @collaboration.current_comparison(reviewed),
      reviewed.check_generation,
    )
    let detail = "/alice/demo/merge-requests/1"
    let (_, html) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=commits&\{coords}",
      cookie,
    )
    assert_true(html.contains("Committed by Committer"))
    for
      route in [
        "tree/ux",
        "commits?rev=ux",
        "commit/\{parent}",
        "merge-requests/1?tab=commits",
      ] {
      let (status, page) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/" + route,
        cookie,
      )
      assert_eq(status.code, 200, msg=route)
      assert_true(page.contains("Committed by Alex Chen"), msg=route)
      assert_false(page.contains("alex@example.invalid"))
      assert_false(page.contains("commit@example.invalid"))
      assert_false(page.contains("data-merged-by="))
    }
    assert_true(html.contains("Commits on Jan 1, 2024"))
    assert_true(html.contains("Commits on Jan 2, 2024"))
    assert_true(html.contains("Commits on Jan 1, 2021"))
    assert_true(!html.contains("2000-01-01"))
    assert_true(html.contains("datetime=\"2024-01-02T00:00:00Z\""))
    assert_true(html.contains("data-time-zone=\"UTC\""))
    for index in 0..<3 {
      assert_true(html.contains("Subject \{index}</a>"))
    }
    assert_true(!html.contains("body &amp; text"))
    assert_true(!html.contains("<script>body"))
    assert_true(!html.contains("文"))
    assert_true(!html.contains("Show commit message"))
    assert_true(!html.contains("View full commit"))
    assert_true(!html.contains("pr-commit-body"))
    assert_true(html.contains("data-copy-sha=\"\{commits[0]}\""))
    assert_true(html.contains("/alice/demo/tree/\{commits[0]}"))
    assert_true(html.contains("commit=\{commits[0]}&amp;commit_page=1"))
    assert_true(!html.contains("mr-sidebar"))
    assert_true(!html.contains("Source tip"))
    assert_true(!html.contains("Target tip"))
    ignore(@test_support.merge_test_commit(dir, "ux", parent, "new version\n"))
    ignore(@db_test.poll_comparison(pool, 1L))
    assert_true(
      @collaboration.refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
      ),
    )
    let (_, old) = @http_test.http_get_path_with_cookie(
      port,
      detail + "?tab=commits&\{coords}",
      cookie,
    )
    assert_true(old.contains("Viewing a saved comparison"))
    assert_true(old.contains("commit=\{commits[0]}&amp;commit_page=1"))
  })
}
