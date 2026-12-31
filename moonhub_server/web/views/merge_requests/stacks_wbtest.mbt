///|
async test "MR detail page renders Web Stack Map for stacked PRs and omits it for standalone PRs" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")

    let sha1 = @test_support.merge_test_commit(dir, "feat-1", base, "one\n")
    ignore(@test_support.merge_test_commit(dir, "feat-2", sha1, "two\n"))
    ignore(@test_support.merge_test_commit(dir, "solo", base, "solo\n"))

    let mr1 = @collaboration.create_merge_request(
      pool, scope, dir, actor, "First layer", "", "feat-1", "master", false,
    )
    let mr2 = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Second layer", "", "feat-2", "feat-1", true,
    )
    let solo = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Standalone", "", "solo", "master", false,
    )

    // Standalone MR must not render Stack Map.
    let (solo_resp, solo_html) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/\{solo.number}",
      alice,
    )
    assert_eq(solo_resp.code, 200)
    assert_false(solo_html.contains("class=\"mr-stack-map\""))

    // Stacked MR renders Stack Map with order, draft badge, and downstack navigation.
    let (stack_resp, stack_html) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/\{mr2.number}",
      alice,
    )
    assert_eq(stack_resp.code, 200)
    assert_true(stack_html.contains("class=\"mr-stack-map\""))
    assert_true(stack_html.contains("2 pull requests onto <code>master</code>"))
    assert_true(stack_html.contains("Downstack !\{mr1.number}"))
    assert_true(stack_html.contains("First layer"))
    assert_true(stack_html.contains("Second layer"))
    assert_true(stack_html.contains("data-stack-current=\"true\""))
    assert_true(stack_html.contains("Stacked pull request (2/2)"))

    // Cycle stack renders safely with circular warning.
    ignore(@test_support.merge_test_commit(dir, "cyc-a", base, "a\n"))
    ignore(@test_support.merge_test_commit(dir, "cyc-b", base, "b\n"))
    let cyc = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Cycle A", "", "cyc-a", "cyc-b", false,
    )
    ignore(
      @collaboration.create_merge_request(
        pool, scope, dir, actor, "Cycle B", "", "cyc-b", "cyc-a", false,
      ),
    )
    let (cyc_resp, cyc_html) = @http_test.http_get_path_with_cookie(
      port,
      "/alice/demo/merge-requests/\{cyc.number}",
      alice,
    )
    assert_eq(cyc_resp.code, 200)
    assert_true(cyc_html.contains("Circular branch dependency detected"))
  })
}
