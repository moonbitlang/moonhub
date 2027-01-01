///|
async test "pull request list filters by author reviewer and base branch alongside status and search" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    ignore(@db_test.add_bob_to_alice(pool))
    let alice_user = @identity.active_user_by_name(pool, "alice")
    let bob_user = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, alice_user, {
      owner: "alice",
      name: "demo",
    })
    let dir = scope.repo.git_dir(root)
    let master = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", master]))
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature/alice-master",
        master,
        "alice master\n",
        preserve_files=true,
      ),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature/bob-master",
        master,
        "bob master\n",
        preserve_files=true,
      ),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature/bob-release",
        master,
        "bob release\n",
        preserve_files=true,
      ),
    )
    let mr1 = @collaboration.create_merge_request(
      pool, scope, dir, alice_user, "Alpha Alice Master", "", "feature/alice-master",
      "master", false,
    )
    let mr2 = @collaboration.create_merge_request(
      pool, scope, dir, bob_user, "Alpha Bob Master", "", "feature/bob-master", "master",
      false,
    )
    let mr3 = @collaboration.create_merge_request(
      pool, scope, dir, bob_user, "Alpha Bob Release", "", "feature/bob-release",
      "release", false,
    )
    @collaboration.request_merge_review(
      pool,
      alice_user,
      scope,
      mr1,
      bob_user.id,
    )
    @collaboration.request_merge_review(
      pool,
      bob_user,
      scope,
      mr3,
      alice_user.id,
    )
    let list = "/alice/demo/merge-requests"
    // Filter by author
    let (s1, by_bob) = @http_test.http_get_path_with_cookie(
      port,
      list + "?author=bob",
      alice,
    )
    assert_eq(s1.code, 200)
    assert_false(by_bob.contains("Alpha Alice Master</a>"))
    assert_true(by_bob.contains("Alpha Bob Master</a>"))
    assert_true(by_bob.contains("Alpha Bob Release</a>"))
    assert_true(
      by_bob.contains(">open <span class=\"pr-tab-count\">2</span></a>"),
    )
    // Filter by reviewer
    let (s2, rev_alice) = @http_test.http_get_path_with_cookie(
      port,
      list + "?reviewer=alice",
      alice,
    )
    assert_eq(s2.code, 200)
    assert_false(rev_alice.contains("Alpha Alice Master</a>"))
    assert_false(rev_alice.contains("Alpha Bob Master</a>"))
    assert_true(rev_alice.contains("Alpha Bob Release</a>"))
    // Filter by base branch
    let (s3, to_release) = @http_test.http_get_path_with_cookie(
      port,
      list + "?target=release",
      alice,
    )
    assert_eq(s3.code, 200)
    assert_false(to_release.contains("Alpha Bob Master</a>"))
    assert_true(to_release.contains("Alpha Bob Release</a>"))
    // Combine author + reviewer + base branch + search + status and verify filter preservation on status tabs
    let (s4, combined) = @http_test.http_get_path_with_cookie(
      port,
      list + "?status=open&q=Alpha&author=bob&reviewer=alice&target=release",
      alice,
    )
    assert_eq(s4.code, 200)
    assert_true(combined.contains("Alpha Bob Release</a>"))
    assert_false(combined.contains("Alpha Bob Master</a>"))
    assert_true(
      combined.contains(
        "?status=merged&amp;q=Alpha&amp;mine=all&amp;author=bob&amp;reviewer=alice&amp;target=release\">merged <span",
      ),
    )
    // Unknown author yields 0 matches cleanly while keeping option visible
    let (s5, unknown) = @http_test.http_get_path_with_cookie(
      port,
      list + "?author=nobody",
      alice,
    )
    assert_eq(s5.code, 200)
    assert_true(unknown.contains("No matching pull requests."))
    assert_true(unknown.contains("<option value=\"nobody\" selected"))
    // Conflicting mine=author (alice) and author=bob returns 0 matches
    let (s6, conflict) = @http_test.http_get_path_with_cookie(
      port,
      list + "?mine=author&author=bob",
      alice,
    )
    assert_eq(s6.code, 200)
    assert_true(conflict.contains("No matching pull requests."))
    ignore(mr2)
  })
}

///|
async test "new pull request page and preview endpoint show branch commits and diff before creation" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let owner = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, owner, {
      owner: "alice",
      name: "demo",
    })
    let dir = scope.repo.git_dir(root)
    let master = @gitops.branch_sha(dir, "master")
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature/alpha",
        master,
        "alpha line one\nalpha line two\n",
        preserve_files=true,
      ),
    )
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature/beta",
        master,
        "beta change only\n",
        preserve_files=true,
      ),
    )
    // Default new PR page renders the preview for the initially selected pair
    let (s1, new_html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/new?target=master&source=feature/alpha",
      alice,
    )
    assert_eq(s1.code, 200)
    assert_true(
      new_html.contains(
        "data-preview-url=\"/alice/demo/merge-requests/preview\"",
      ),
    )
    assert_true(new_html.contains("id=\"mr-branch-preview\""))
    assert_true(new_html.contains("Preview changes"))
    assert_true(new_html.contains("1 commit"))
    assert_true(new_html.contains("1 file changed"))
    assert_true(new_html.contains("+alpha line one"))
    assert_true(new_html.contains("+alpha line two"))
    // Preview endpoint refreshes diff when compare branch changes
    let (s2, beta_preview) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/preview?target=master&source=feature/beta",
      alice,
    )
    assert_eq(s2.code, 200)
    assert_true(beta_preview.contains("+beta change only"))
    assert_false(beta_preview.contains("+alpha line one"))
    // Same source and target shows guidance message
    let (s3, same_branch) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/preview?target=master&source=master", alice,
    )
    assert_eq(s3.code, 200)
    assert_true(
      same_branch.contains(
        "Choose different source and target branches to preview changes.",
      ),
    )
    // Unauthorized user cannot fetch preview
    let (s4, _) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/preview?target=master&source=feature/alpha",
      bob,
    )
    assert_eq(s4.code, 404)
  })
}
