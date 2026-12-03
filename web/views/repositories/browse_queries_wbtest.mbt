///|
async test "deferred browse requests keep their commit, recheck visibility and reject a replacement repository" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let scope = @repository.repository_scope(pool, actor, repo)
    @repository.change_repository_visibility(
      pool,
      root,
      actor,
      repo,
      scope.id,
      "private",
      "public",
    )
    let old = @gitops.commit_at_ref(git_dir, "master").unwrap()
    let endpoint = "/alice/demo/-/browse/\{old}"
    let identity = "repo_id=\{scope.id.to_string()}"
    let (response, home) = @web_testkit.http_get_path(port, "/alice/demo")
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
      let (response, body) = @web_testkit.http_get_path(port, url)
      assert_eq(response.code, 200, msg=body)
      assert_eq(
        response.headers.get("cache-control"),
        Some("private, no-store"),
      )
      assert_true(body.contains(expected), msg=body)
    }
    let (_, fresh) = @web_testkit.http_get_path(port, "/alice/demo")
    assert_true(fresh.contains("/-/browse/\{head}/count"))
    assert_false(fresh.contains("1</strong> commit"))
    let (_, pinned) = @web_testkit.http_get_path(
      port,
      "/alice/demo/tree/\{old}",
    )
    assert_false(pinned.contains("data-history-row"))
    assert_true(pinned.contains("1</strong> commit"))

    @repository.change_repository_visibility(
      pool,
      root,
      actor,
      repo,
      scope.id,
      "public",
      "private",
    )
    for url in [count, history, files, fallback] {
      let (response, _) = @web_testkit.http_get_path(port, url)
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
      scope.id,
      "private",
      "public",
    )
    ignore(
      @repository.transfer_repository(
        pool,
        root,
        actor,
        repo,
        scope.id,
        3L,
        repo.path(),
      ),
    )
    @repository.create_managed_repository(pool, root, repo, "public", false)
    for url in [count, history, files, fallback] {
      assert_eq(@web_testkit.http_get_path(port, url).0.code, 404)
    }
  })
}
