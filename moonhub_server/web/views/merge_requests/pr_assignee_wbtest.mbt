///|
async test "pull request assignees work independently from reviewers and approval requirements" {
  @repo_test.with_repository_test_app(@page_test.pages(merge_pages), (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice_cookie = sessions.alice
    let bob_cookie = sessions.bob
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let admin = @identity.active_user_by_name(pool, "admin")
    ignore(@db_test.add_bob_to_alice(pool))
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(
      @test_support.merge_test_commit(dir, "assignee-feat", base, "feature\n"),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Assignee test", "", "assignee-feat", "master", false,
    )
    assert_eq(mr.assignee_id, None)

    let url = "/alice/demo/merge-requests/1"
    let (res0, html0) = @http_test.http_get_path_with_cookie(
      port, url, alice_cookie,
    )
    assert_eq(res0.code, 200)
    assert_true(html0.contains("id=\"mr-assignees-heading\">Assignee</h2>"))
    assert_true(html0.contains("Unassigned"))
    let csrf = @http_test.extract_attr(html0, "name=\"csrf_token\"", "value=\"")

    // Author can be assigned to their own PR without requesting review.
    let (assign_self, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/assignee",
      "csrf_token=\{csrf}&assignee=\{alice.id.0}",
      alice_cookie,
    )
    assert_eq(assign_self.code, 303)
    let after_self = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(after_self.assignee_id, Some(alice.id))
    assert_true(
      @collaboration.review_requests(pool, alice, scope, after_self).is_empty(),
    )
    assert_true(
      @collaboration.inbox_items(pool, alice, "reviews", 1L).is_empty(),
    )
    let alice_assigned = @collaboration.inbox_items(pool, alice, "assigned", 1L)
    assert_eq(alice_assigned.length(), 1)
    assert_true(alice_assigned[0].url().contains("/merge-requests/1"))
    assert_eq(alice_assigned[0].number, 1L)

    // Non-author non-manager contributor cannot change PR assignee.
    let (_, bob_html) = @http_test.http_get_path_with_cookie(
      port, url, bob_cookie,
    )
    let bob_csrf = @http_test.extract_attr(
      bob_html, "name=\"csrf_token\"", "value=\"",
    )
    let (forbidden, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/assignee",
      "csrf_token=\{bob_csrf}&assignee=\{bob.id.0}",
      bob_cookie,
    )
    assert_eq(forbidden.code, 403)

    // Submit an approval from admin, then change assignee to bob: approval stays intact and no review request is created for bob.
    @collaboration.submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      1L,
      {
        merge_base_sha: after_self.merge_base_sha.unwrap(),
        head_sha: after_self.head_sha.unwrap(),
        target: after_self.target,
        check_generation: after_self.check_generation,
      },
      Approve("LGTM"),
    )
    assert_eq(@collaboration.merge_review_counts(pool, scope, after_self).0, 1L)

    let (assign_bob, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/assignee",
      "csrf_token=\{csrf}&assignee=\{bob.id.0}",
      alice_cookie,
    )
    assert_eq(assign_bob.code, 303)
    let after_bob = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(after_bob.assignee_id, Some(bob.id))
    assert_eq(after_bob.assignee, bob.display_name)
    assert_eq(@collaboration.merge_review_counts(pool, scope, after_bob).0, 1L)
    assert_true(
      @collaboration.review_requests(pool, alice, scope, after_bob).is_empty(),
    )
    assert_true(@collaboration.inbox_items(pool, bob, "reviews", 1L).is_empty())
    assert_eq(@collaboration.inbox_items(pool, bob, "assigned", 1L).length(), 1)

    // PR list filters distinguish assignee from reviewer.
    let (list_by_assignee, list_html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests?status=open&assignee=bob", alice_cookie,
    )
    assert_eq(list_by_assignee.code, 200)
    assert_true(list_html.contains("Assignee test"))
    assert_true(list_html.contains("Assigned to \{bob.display_name}"))

    let (list_by_mine, mine_html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests?status=open&mine=assigned", bob_cookie,
    )
    assert_eq(list_by_mine.code, 200)
    assert_true(mine_html.contains("Assignee test"))

    let (list_by_reviewer, rev_html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests?status=open&reviewer=bob", alice_cookie,
    )
    assert_eq(list_by_reviewer.code, 200)
    assert_true(!rev_html.contains("Assignee test"))

    // Clearing assignee via assignee=0 resets to Unassigned without affecting approvals.
    let (clear_res, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/assignee",
      "csrf_token=\{csrf}&assignee=0",
      alice_cookie,
    )
    assert_eq(clear_res.code, 303)
    let cleared = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(cleared.assignee_id, None)
    assert_eq(@collaboration.merge_review_counts(pool, scope, cleared).0, 1L)
    assert_true(
      @collaboration.inbox_items(pool, bob, "assigned", 1L).is_empty(),
    )
  })
}
