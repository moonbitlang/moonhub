///|
async test "directory commit summary separates detail links from revision history and handles empty repositories" {
  @repo_test.with_repository_test_app(@page_test.pages(browser_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let dir = root + "/alice/demo.git"
    let sha = @gitops.branch_sha(dir, "master")
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/heads/feature/history", sha]),
    )
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/tags/feature/history", sha]),
    )
    let (_, cold) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_true(cold.contains("Loading commit count"))
    assert_eq(
      @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/-/browse/\{sha}/count?repo_id=1",
        cookie,
      ).0.code,
      200,
    )
    for rev in ["master", "feature/history", sha] {
      for suffix in ["?rev=", "/tree/"] {
        let (response, body) = @http_test.http_get_path_with_cookie(
          port,
          "/alice/demo" + suffix + @web_context.url_escape_path(rev),
          cookie,
        )
        assert_eq(response.code, 200, msg=body)
        let summary = body.split("class=\"commit-summary\">").collect()[1]
          .split("<div class=\"table-frame file-table\">")
          .collect()[0]
        assert_eq(
          summary.split("href=\"/alice/demo/commit/" + sha + "\"").count(),
          3,
        )
        assert_true(
          summary.contains(
            "href=\"/alice/demo/commits?rev=" +
            @web_context.url_escape_path(rev) +
            "\"",
          ),
        )
        assert_true(summary.contains("data-icon=\"history\""))
        assert_true(summary.contains("<strong>1</strong> commit</span></a>"))
        assert_true(!body.contains(">History</a>"))
      }
    }
    let (_, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/blob/master/README.md", cookie,
    )
    assert_true(body.contains(">History</a>"))
    assert_true(body.contains("aria-label=\"Directory navigation\""))
    @repository.create_managed_repository(
      pool,
      root,
      { owner: "alice", name: "empty", },
      "private",
      false,
    )
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/empty", cookie,
    )
    assert_eq(response.code, 200, msg=body)
    assert_true(body.contains("No commits yet."))
    assert_true(body.contains("class=\"commit-history\""))
    assert_true(body.contains("<strong>0</strong> commits</span></a>"))
    assert_true(!body.contains("href=\"/alice/empty/commit/"))
    let (response, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/empty/commits", cookie,
    )
    assert_eq(response.code, 200)
    assert_true(body.contains("No commits."))
  })
}

///|
async test "repository commit counts follow the selected revision beyond the history limit" {
  @repo_test.with_repository_test_app(@page_test.pages(browser_pages), (
    port,
    _,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let dir = root + "/alice/demo.git"
    let base = @gitops.branch_sha(dir, "master")
    let tree = @gitops.run_git(dir, ["rev-parse", base + "^{tree}"])
      .trim()
      .to_owned()
    let mut head = base
    for i in 0..<51 {
      head = @gitops.merge_git(dir, [
          "commit-tree",
          tree,
          "-p",
          head,
          "-m",
          "History commit \{i}",
        ])
        .trim()
        .to_owned()
    }
    ignore(
      @gitops.run_git(dir, ["update-ref", "refs/heads/feature/history", head]),
    )
    ignore(@gitops.run_git(dir, ["update-ref", "refs/tags/v1", base]))
    for
      (route, sha, count) in [
        ("/alice/demo", base, "1"),
        ("/alice/demo?rev=feature%2Fhistory", head, "52"),
        ("/alice/demo/tree/feature/history", head, "52"),
        ("/alice/demo/tree/feature/history/src", head, "52"),
        ("/alice/demo?rev=v1", base, "1"),
        ("/alice/demo/tree/" + head, head, "52"),
      ] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, route, cookie,
      )
      assert_eq(response.code, 200, msg=route + body)
      let href = "/alice/demo/-/browse/\{sha}/count?repo_id=1"
      if body.contains("data-browse-count") {
        assert_true(body.contains(href), msg=route)
      }
      let (response, data) = @http_test.http_get_path_with_cookie(
        port, href, cookie,
      )
      assert_eq(response.code, 200, msg=data)
      assert_true(data.contains("\"count\":\"\{count}\""), msg=route + data)
      let (_, warm) = @http_test.http_get_path_with_cookie(port, route, cookie)
      let label = if count == "1" { "commit" } else { "commits" }
      assert_true(
        warm.contains("<strong>\{count}</strong> \{label}</span></a>"),
        msg=route,
      )
    }
  })
}
