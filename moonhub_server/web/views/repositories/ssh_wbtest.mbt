///|
async test "unborn repositories show first-push guidance according to SSH access and write permission" {
  let root = @fs.tmpdir(prefix="moonhub-empty-")
  defer @fs.remove(root, recursive=true)
  @page_test.with_test_app(
    browser_pages,
    (port, pool, sessions) => {
      let alice = sessions.alice
      let bob = sessions.bob
      let repo : @domain.RepoId = { owner: "alice", name: "empty", }
      let git_dir = repo.git_dir(root)
      let path = "/alice/empty"
      @repository.create_managed_repository(pool, root, repo, "public", false)
      let (files, body) = @http_test.http_get_path_with_cookie(
        port, path, alice,
      )
      assert_eq(files.code, 200)
      assert_true(
        body.contains("Contact a site administrator to set up SSH access"),
      )
      assert_true(!body.contains("git push --"))
      assert_true(body.contains("class=\"repo-clone\""))
      assert_true(body.contains("class=\"commit-history\""))
      assert_true(body.contains("<strong>0</strong> commits"))
      assert_true(body.contains("aria-label=\"Releases\""))
      assert_true(!body.contains("branch-picker"))
      assert_true(!body.contains("Go to file"))
      assert_true(!body.contains("file-table"))
      let (commits, body) = @http_test.http_get_path_with_cookie(
        port,
        path + "/commits",
        alice,
      )
      assert_eq(commits.code, 200)
      assert_true(body.contains("No commits."))
      for invalid in [path + "?rev=missing", path + "/tree/missing"] {
        assert_eq(
          @http_test.http_get_path_with_cookie(port, invalid, alice).0.code,
          404,
        )
      }
      let admin = @identity.active_user_by_name(pool, "admin")
      @repository.save_ssh_endpoint(
        pool, admin, @repository.no_ssh_address_config, "git.example.com", "12222",
      )
      let url = "ssh://git@git.example.com:12222/alice/empty.git"
      for
        (response, body) in [
          @http_test.http_get_path(port, path),
          @http_test.http_get_path_with_cookie(port, path, bob),
        ] {
        assert_eq(response.code, 200)
        assert_true(body.contains("Waiting for the first commit."))
        assert_true(body.contains(url))
        assert_true(!body.contains("git push --"))
        assert_true(!body.contains("Contact a site administrator"))
      }
      ignore(
        @gitops.run_git(git_dir, ["symbolic-ref", "HEAD", "refs/tags/unborn"]),
      )
      let (fallback, body) = @http_test.http_get_path_with_cookie(
        port, path, alice,
      )
      assert_eq(fallback.code, 200)
      assert_true(
        body.contains("This command pushes your current local branch."),
      )
      assert_true(body.contains("<code>git push -- '\{url}' 'HEAD'</code>"))

      let branch = "topic/it's-ready"
      let branch_ref = "refs/heads/\{branch}"
      ignore(@gitops.run_git(git_dir, ["symbolic-ref", "HEAD", branch_ref]))
      ignore(@db_test.add_bob_to_alice(pool))
      let (writer, body) = @http_test.http_get_path_with_cookie(port, path, bob)
      assert_eq(writer.code, 200)
      assert_true(
        body.contains("<a href=\"/-/settings/ssh-keys\">SSH keys</a>"),
      )
      assert_true(
        body.contains(
          "<code>git push -- '\{url}' 'HEAD:refs/heads/topic/it'\\''s-ready'</code>",
        ),
      )
      ignore(
        @gitops.run_git("\{@web_testkit.test_repo_root}/alice/demo.git", [
          "push",
          "--",
          git_dir,
          "HEAD:\{branch_ref}",
        ]),
      )
      let (first_push, body) = @http_test.http_get_path_with_cookie(
        port, path, bob,
      )
      assert_eq(first_push.code, 200)
      assert_true(body.contains("README.md"))
      assert_true(body.contains("branch-picker"))
      assert_true(body.contains("Go to file"))
      assert_true(!body.contains("repository-first-push"))
      let scope = @repository.readable_repository_scope(pool, None, repo)
      let pushed = @gitops.commit_at_ref(git_dir, "HEAD").unwrap()
      let endpoint = "\{path}/-/browse/\{pushed}/count?repo_id=\{scope.id.to_string()}"
      assert_true(body.contains(endpoint))
      let (response, count) = @http_test.http_get_path_with_cookie(
        port, endpoint, bob,
      )
      assert_eq(response.code, 200)
      assert_true(count.contains("\"count\":\"1\""))

      let tree = @gitops.merge_git(git_dir, ["mktree"]).trim().to_owned()
      let commit = @gitops.run_git(git_dir, [
          "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "commit-tree",
          tree, "-p", "HEAD", "-m", "Empty file tree",
        ])
        .trim()
        .to_owned()
      ignore(@gitops.run_git(git_dir, ["update-ref", branch_ref, commit]))
      let (empty_tree, body) = @http_test.http_get_path_with_cookie(
        port, path, bob,
      )
      assert_eq(empty_tree.code, 200)
      assert_true(body.contains("No files."))
      assert_true(body.contains("Go to file"))
      assert_true(!body.contains("repository-first-push"))
      let endpoint = "\{path}/-/browse/\{commit}/count?repo_id=\{scope.id.to_string()}"
      assert_true(body.contains(endpoint))
      let (response, count) = @http_test.http_get_path_with_cookie(
        port, endpoint, bob,
      )
      assert_eq(response.code, 200)
      assert_true(count.contains("\"count\":\"2\""))
    },
    repo_root=root,
  )
}

///|
async test "dangling defaults preserve repository pages without changing HEAD" {
  @repo_test.with_repository_test_app(@page_test.pages(browser_pages), (
    port,
    _,
    root,
    sessions,
  ) => {
    let cookie = sessions.alice
    let git_dir = root + "/alice/demo.git"
    let sha = @gitops.run_git(git_dir, ["rev-parse", "master"])
      .trim()
      .to_owned()
    ignore(
      @gitops.run_git(git_dir, [
        "update-ref", "refs/heads/feature/selfhost", sha,
      ]),
    )
    ignore(@gitops.run_git(git_dir, ["update-ref", "-d", "refs/heads/master"]))
    ignore(
      @gitops.run_git(git_dir, ["symbolic-ref", "HEAD", "refs/heads/main"]),
    )
    for route in ["/alice/demo", "/alice/demo/tree", "/alice/demo/commits"] {
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, route, cookie,
      )
      assert_eq(response.code, 200, msg=body)
      assert_true(body.contains("</span>Branch: feature/selfhost</summary>"))
      if route.has_suffix("commits") {
        assert_true(
          body.contains(
            "href=\"/alice/demo/commits?rev=feature/selfhost\">Branch: feature/selfhost</a>",
          ),
        )
        assert_true(body.contains("initial fixture commit"))
        assert_true(body.contains("href=\"/alice/demo/commit/\{sha}\""))
      } else {
        assert_true(body.contains("README.md"))
      }
    }
    let (file, body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/blob/feature/selfhost/README.md", cookie,
    )
    assert_eq(file.code, 200)
    assert_true(body.contains("hello fixture moonhub"))
    for
      route in [
        "/alice/demo?rev=missing", "/alice/demo/tree/missing", "/alice/demo/commits?rev=missing",
      ] {
      assert_eq(
        @http_test.http_get_path_with_cookie(port, route, cookie).0.code,
        404,
      )
    }
    assert_eq(@gitops.default_ref(git_dir), "main")
    // Retention refs alone are not an alternative public branch.
    ignore(
      @gitops.run_git(git_dir, [
        "update-ref", "refs/moonhub/pipelines/private", sha,
      ]),
    )
    ignore(
      @gitops.run_git(git_dir, [
        "update-ref", "-d", "refs/heads/feature/selfhost",
      ]),
    )
    let (files, files_body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", cookie,
    )
    assert_eq(files.code, 200)
    assert_true(files_body.contains("This repository is empty"))
    let (commits, commits_body) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/commits", cookie,
    )
    assert_eq(commits.code, 200)
    assert_true(commits_body.contains("No commits."))
    assert_false(commits_body.contains("branch-picker"))
  })
}
