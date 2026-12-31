///|
async test "deferred browse requests keep their commit, recheck visibility and reject a replacement repository" {
  @repo_test.with_repository_test_app(@page_test.pages(browser_pages), (
    port,
    pool,
    root,
    _,
  ) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let scope = @repository.repository_scope(pool, actor, repo)
    @repository.change_repository_visibility(
      pool,
      root,
      actor,
      repo,
      scope.id.0,
      "private",
      "public",
    )
    let old = @gitops.commit_at_ref(git_dir, "master").unwrap()
    let endpoint = "/alice/demo/-/browse/\{old}"
    let identity = "repo_id=\{scope.id.to_string()}"
    let (response, home) = @http_test.http_get_path(port, "/alice/demo")
    assert_eq(response.code, 200)
    assert_true(home.contains(endpoint + "/count"))
    assert_true(home.contains("data-history-row"))
    assert_false(home.contains("data-file-result=\"\""))
    let head = @gitops.merge_git(git_dir, [
        "commit-tree", "master^{tree}", "-p", old, "-m", "Move the branch",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.run_git(git_dir, ["update-ref", "refs/heads/master", head]))
    let count = "\{endpoint}/count?\{identity}"
    let history = "\{endpoint}/history?\{identity}&row=0&row=1"
    let files = "\{endpoint}/files?\{identity}&q=README"
    let fallback = "\{endpoint}/history?\{identity}&view=page"
    for
      (url, expected) in [
        (count, "\"count\":\"1\""),
        (history, "/alice/demo/commit/" + old),
        (files, "/alice/demo/blob/\{old}/README.md"),
        (fallback, "Directory history"),
      ] {
      let (response, body) = @http_test.http_get_path(port, url)
      assert_eq(response.code, 200, msg=body)
      assert_eq(
        response.headers.get("cache-control"),
        Some("private, no-store"),
      )
      assert_true(body.contains(expected), msg=body)
    }
    let (_, fresh) = @http_test.http_get_path(port, "/alice/demo")
    assert_true(fresh.contains("/-/browse/\{head}/count"))
    assert_false(fresh.contains("1</strong> commit"))
    let (_, pinned) = @http_test.http_get_path(port, "/alice/demo/tree/\{old}")
    assert_false(pinned.contains("data-history-row"))
    assert_true(pinned.contains("1</strong> commit"))

    @repository.change_repository_visibility(
      pool,
      root,
      actor,
      repo,
      scope.id.0,
      "public",
      "private",
    )
    for url in [count, history, files, fallback] {
      let (response, _) = @http_test.http_get_path(port, url)
      assert_eq(response.code, 404)
      assert_eq(
        response.headers.get("cache-control"),
        Some("private, no-store"),
      )
    }

    @repository.change_repository_visibility(
      pool,
      root,
      actor,
      repo,
      scope.id.0,
      "private",
      "public",
    )
    ignore(
      @repository.transfer_repository(
        pool,
        root,
        actor,
        repo,
        scope.id.0,
        3L,
        repo.path(),
      ),
    )
    @repository.create_managed_repository(pool, root, repo, "public", false)
    for url in [count, history, files, fallback] {
      assert_eq(@http_test.http_get_path(port, url).0.code, 404)
    }
  })
}

///|
async test "repository pages browse the original commit and blob behind replacement refs" {
  @repo_test.with_repository_test_app(@page_test.pages(browser_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")
    let content = "Original file contents\n"
    let head = @test_support.merge_test_commit(
      dir,
      "master",
      base,
      content,
      preserve_files=true,
    )
    let blob = @gitops.run_git(dir, ["rev-parse", head + ":README.md"])
      .trim()
      .to_owned()
    let replacement_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="Replacement blob contents with a different length\n",
      )
      .trim()
      .to_owned()
    let replacement_tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input="100644 blob \{replacement_blob}\tREADME.md\n",
      )
      .trim()
      .to_owned()
    let replacement = @gitops.merge_git(dir, [
        "commit-tree", replacement_tree, "-m", "Replacement commit title",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["tag", "-m", "Inner tag", "inner", head]))
    ignore(@gitops.merge_git(dir, ["tag", "-m", "Outer tag", "outer", "inner"]))
    ignore(@gitops.merge_git(dir, ["tag", "-m", "Another tag", "other", base]))
    ignore(@gitops.run_git(dir, ["replace", "inner", "other"]))
    ignore(@gitops.run_git(dir, ["replace", head, replacement]))
    ignore(@gitops.run_git(dir, ["replace", blob, replacement_blob]))
    let get = async fn(path) {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo" + path,
        cookie,
      )
      assert_eq(response.code, 200, msg=body)
      (response, body)
    }

    let (_, home) = get("")
    assert_true(home.contains("Update master: Original file contents"))
    assert_false(home.contains("Replacement commit title"))
    let endpoint = "/-/browse/\{head}"
    let query = "?repo_id=\{scope.id}"
    assert_true(home.contains("/alice/demo" + endpoint + "/count"))
    assert_true(get(endpoint + "/count" + query).1.contains("\"count\":\"2\""))
    assert_true(
      get(endpoint + "/history" + query + "&row=0&row=1").1.contains(
        "Update master: Original file contents",
      ),
    )
    assert_true(
      get(endpoint + "/files" + query + "&q=src").1.contains(
        "/alice/demo/blob/\{head}/src/main.mbt",
      ),
    )

    for rev in [head, "outer"] {
      let (_, tree) = get("/tree/\{rev}/src")
      assert_true(tree.contains("main.mbt"))
      let file_url = "/blob/\{rev}/README.md"
      let (_, preview) = get(file_url)
      assert_true(preview.contains("Original file contents"))
      assert_false(preview.contains("Replacement blob contents"))
      let (response, download) = get(file_url + "?download=1")
      assert_eq(download, content)
      assert_eq(
        response.headers.get("content-length"),
        Some(content.length().to_string()),
      )
    }
    for query in ["", "?rev=\{head}", "?rev=outer"] {
      let (_, commits) = get("/commits" + query)
      assert_true(commits.contains("Update master: Original file contents"))
      assert_true(commits.contains("initial fixture commit"))
      assert_false(commits.contains("Replacement commit title"))
    }
    let (_, commit) = get("/commit/\{head}")
    assert_true(commit.contains("Update master: Original file contents"))
    assert_true(commit.contains("+Original file contents"))
    assert_false(commit.contains("Replacement"))
  })
}

///|
async test "large ref sets use lazy branch picker and search files past the 5,000 prefix cap" {
  @repo_test.with_repository_test_app(@page_test.pages(browser_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")
    let blob = @gitops.run_git(dir, ["rev-parse", "master:README.md"])
      .trim()
      .to_owned()
    let tree_input = StringBuilder()
    for i in 0..<5500 {
      tree_input.write_string("100644 blob \{blob}\ta-entry-\{i}.txt\u{0}")
    }
    tree_input.write_string("100644 blob \{blob}\tz-deep-target-5999.mbt\u{0}")
    let big_tree = @gitops.merge_git(
        dir,
        ["mktree", "-z"],
        input=tree_input.to_string(),
      )
      .trim()
      .to_owned()
    let head = @gitops.merge_git(dir, [
        "commit-tree", big_tree, "-p", base, "-m", "Many files and refs",
      ])
      .trim()
      .to_owned()
    let ref_updates = StringBuilder()
    ref_updates.write_string("update refs/heads/master \{head}\n")
    for i in 0..<140 {
      ref_updates.write_string("create refs/heads/topic-\{i} \{base}\n")
    }
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--stdin"],
        input=ref_updates.to_string(),
      ),
    )

    // Anonymous caller must be rejected on private /-/browse/refs with private, no-store.
    let (anon_res, _) = @http_test.http_get_path(
      port, "/alice/demo/-/browse/refs",
    )
    assert_eq(anon_res.code, 404)
    assert_eq(anon_res.headers.get("cache-control"), Some("private, no-store"))

    let get = async fn(path) {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo" + path,
        cookie,
      )
      assert_eq(response.code, 200, msg=body)
      (response, body)
    }

    // Home and commits pages use remote branch picker rather than inlining 140+ links.
    let (_, home) = get("")
    assert_true(
      home.contains("data-branch-picker=\"/alice/demo/-/browse/refs\""),
      msg=home,
    )
    assert_false(home.contains("data-branch-choice=\"topic-139\""))
    let (_, commits) = get("/commits")
    assert_true(
      commits.contains(
        "data-branch-picker=\"/alice/demo/-/browse/refs?target=commits\"",
      ),
    )
    assert_false(commits.contains("data-branch-choice=\"topic-139\""))

    // Paginated JSON endpoint filters by ref name and preserves directory path.
    let (page1_res, page1) = get("/-/browse/refs?page=1")
    assert_eq(page1_res.headers.get("cache-control"), Some("private, no-store"))
    assert_true(page1.contains("\"has_next\":true"), msg=page1)
    let (_, filtered) = get("/-/browse/refs?q=topic-139&path=src")
    assert_true(filtered.contains("\"name\":\"topic-139\""), msg=filtered)
    assert_true(
      filtered.contains("/alice/demo?rev=topic-139&path=src"),
      msg=filtered,
    )
    assert_true(filtered.contains("\"total\":1"), msg=filtered)

    // No-JS view=page fallback renders searchable HTML.
    let (_, fallback) = get("/-/browse/refs?view=page&q=topic-139")
    assert_true(fallback.contains("Branch: topic-139"), msg=fallback)
    assert_true(fallback.contains("1 matching branch or tag"), msg=fallback)

    // File search finds paths beyond the 5,000-entry prefix index.
    let (_, files) = get(
      "/-/browse/\{head}/files?repo_id=\{scope.id}&q=z-deep-target-5999",
    )
    assert_true(
      files.contains("/alice/demo/blob/\{head}/z-deep-target-5999.mbt"),
      msg=files,
    )
    assert_true(files.contains("\"total\":1"), msg=files)
    assert_true(files.contains("\"truncated\":false"), msg=files)

    // Once the repository is public, anonymous callers can query /-/browse/refs too.
    @repository.change_repository_visibility(
      pool,
      root,
      actor,
      repo,
      scope.id.0,
      "private",
      "public",
    )
    let (pub_res, pub_body) = @http_test.http_get_path(
      port, "/alice/demo/-/browse/refs?q=topic-139",
    )
    assert_eq(pub_res.code, 200, msg=pub_body)
    assert_true(pub_body.contains("\"name\":\"topic-139\""), msg=pub_body)
  })
}

///|
async test "blob download saturation returns 503 without blocking previews and splits metrics" {
  let blob_downloads = @async.Semaphore(1)
  let metrics = @web_context.HttpMetrics::new()
  let app_module : @moonback.Module = Module(ctx => {
    ctx.add_middleware(@web_context.http_observability_middleware(metrics))
    ctx.provide(@web_context.tree_history_key, @gitops.TreeHistory::new())
    ctx.provide(
      @web_context.git_https_origin_key,
      ctx.config().get_custom(@web_context.git_https_origin_key).unwrap_or(None),
    )
    ctx.use_(@repo_test.diff_services)
    ctx.use_(@repo_test.release_service)
    ctx.use_(index_module)
    register_repo_browser(
      ctx,
      blob_downloads~,
      blob_download_wait_timeout_ms=40,
    )
  })
  @repo_test.with_repository_test_app(@page_test.pages(app_module), (
    port,
    _pool,
    _root,
    sessions,
  ) => {
    let url = "/alice/demo/blob/master/README.md"
    blob_downloads.acquire()
    let (busy, _) = @http_test.http_get_path_with_cookie(
      port,
      url + "?download=1",
      sessions.alice,
    )
    assert_eq(busy.code, 503)
    assert_eq(busy.headers.get("retry-after"), Some("2"))

    let (preview, body) = @http_test.http_get_path_with_cookie(
      port,
      url,
      sessions.alice,
    )
    assert_eq(preview.code, 200)
    assert_true(body.contains("README.md"))

    blob_downloads.release()
    let (ok, data) = @http_test.http_get_path_with_cookie(
      port,
      url + "?download=1",
      sessions.alice,
    )
    assert_eq(ok.code, 200)
    assert_false(data.is_empty())
    assert_true(blob_downloads.try_acquire())
    blob_downloads.release()

    let routes = metrics.snapshot().routes
    assert_true(
      routes.iter().any(r => r.route == "/:owner/:repo/blob/*" && r.count == 1L),
    )
    assert_true(
      routes
      .iter()
      .any(r => {
        r.route == "/:owner/:repo/blob/*?download=1" &&
        r.count == 2L &&
        r.status_5xx == 1L
      }),
    )
  })
}
