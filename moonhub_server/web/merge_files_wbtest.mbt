///|
async test "View file uses the raw reviewed revision even with Git replacements" {
  @repo_test.with_repository_test_app(
    app_module,
    (port, pool, root, sessions) => {
      let cookie = sessions.alice
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let scope = @repository.repository_scope(pool, actor, repo)
      let dir = repo.git_dir(root)
      let base = @gitops.branch_sha(dir, "master")
      let head = @test_support.merge_test_commit(
        dir, "review", base, "Raw source\n",
      )
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "Review replacements", "", "review", "master", false,
      )
      let blob = @gitops.run_git(dir, ["rev-parse", head + ":README.md"])
        .trim()
        .to_owned()
      let replacement_blob = @gitops.merge_git(
          dir,
          ["hash-object", "-w", "--stdin"],
          input="Replacement source\n",
        )
        .trim()
        .to_owned()
      let tree = @gitops.merge_git(
          dir,
          ["mktree"],
          input="100644 blob \{blob}\tREADME.md\n100644 blob \{blob}\treplacement-only.txt\n",
        )
        .trim()
        .to_owned()
      let replacement = @gitops.merge_git(dir, [
          "commit-tree", tree, "-p", base, "-m", "Replacement commit",
        ])
        .trim()
        .to_owned()
      ignore(@gitops.run_git(dir, ["replace", head, replacement]))
      ignore(@gitops.run_git(dir, ["replace", blob, replacement_blob]))
      let (response, html) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/merge-requests/\{mr.number}?tab=changes&base_sha=\{base}&head_sha=\{head}&target=master",
        cookie,
      )
      assert_eq(response.code, 200, msg=html)
      assert_false(html.contains("replacement-only.txt"))
      assert_true(html.contains("data-repo-url=\"/alice/demo\""))
      assert_true(html.contains("href=\"/alice/demo/blob/\{head}/README.md\""))
      let (response, commit) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/commit/\{head}?fixed=1",
        cookie,
      )
      assert_eq(response.code, 200, msg=commit)
      assert_false(commit.contains("replacement-only.txt"))
      assert_true(commit.contains("data-repo-url=\"/alice/demo\""))
      assert_true(
        commit.contains("href=\"/alice/demo/blob/\{head}/README.md\""),
      )
    },
    moondiff=true,
  )
}
