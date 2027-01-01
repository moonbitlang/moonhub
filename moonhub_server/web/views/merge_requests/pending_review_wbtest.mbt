///|
async test "reviewers can save, edit, discard, and atomically publish pending inline comments with a review" {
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
    ignore(@db_test.add_bob_to_alice(pool))
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(
      @test_support.merge_test_commit(
        dir, "pending-review-feat", base, "line1\nline2\nline3\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Pending review test", "", "pending-review-feat",
      "master", false,
    )
    let base_sha = mr.merge_base_sha.unwrap()
    let head_sha = mr.head_sha.unwrap()
    let target_sha = mr.target_sha.unwrap()
    let url = "/alice/demo/merge-requests/1"
    let changes_url = "\{url}?tab=changes&base_sha=\{base_sha}&head_sha=\{head_sha}&target=master"

    let (res0, bob_html0) = @http_test.http_get_path_with_cookie(
      port, changes_url, bob_cookie,
    )
    assert_eq(res0.code, 200)
    assert_true(bob_html0.contains("name=\"submit_mode\" value=\"pending\""))
    let bob_csrf = @http_test.extract_attr(
      bob_html0, "name=\"csrf_token\"", "value=\"",
    )

    // 1. Bob adds two pending inline comments.
    let make_inline_form = (line : Int32, body : String, submit_mode : String) => {
      "csrf_token=\{bob_csrf}&base_sha=\{base_sha}&head_sha=\{head_sha}&target=master&target_sha=\{target_sha}&commit=&path=README.md&side=new&start_line=\{line}&end_line=\{line}&body=\{body}" +
      (if submit_mode.is_empty() { "" } else { "&submit_mode=\{submit_mode}" })
    }
    let (p1, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/inline-comment?tab=changes",
      make_inline_form(1, "First+pending+note", "pending"),
      bob_cookie,
    )
    assert_eq(p1.code, 303)
    let (p2, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/inline-comment?tab=changes",
      make_inline_form(2, "Second+pending+note", "pending"),
      bob_cookie,
    )
    assert_eq(p2.code, 303)

    // Pending comments are private to Bob and not published yet.
    let bob_pending = @collaboration.list_pending_merge_comments(
      pool, scope, bob, mr,
    )
    assert_eq(bob_pending.length(), 2)
    assert_true(
      @collaboration.list_pending_merge_comments(pool, scope, alice, mr).is_empty(),
    )
    assert_true(
      @collaboration.list_merge_discussions(pool, scope, alice, mr, 1L).is_empty(),
    )

    // Bob sees the pending review panel and Finish review (2), while Alice sees neither.
    let (_, bob_changes) = @http_test.http_get_path_with_cookie(
      port, changes_url, bob_cookie,
    )
    assert_true(bob_changes.contains("Finish review (2)"))
    assert_true(bob_changes.contains("First pending note"))
    assert_true(bob_changes.contains("Second pending note"))
    let (_, alice_changes) = @http_test.http_get_path_with_cookie(
      port, changes_url, alice_cookie,
    )
    assert_false(alice_changes.contains("First pending note"))
    assert_false(alice_changes.contains("id=\"pending-review\""))

    // 2. Alice cannot edit or discard Bob's pending comments.
    let alice_csrf = @http_test.extract_attr(
      alice_changes, "name=\"csrf_token\"", "value=\"",
    )
    let (alice_edit, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/edit-pending-comment",
      "csrf_token=\{alice_csrf}&pending_comment=\{bob_pending[0].id}&body=hijack",
      alice_cookie,
    )
    assert_eq(alice_edit.code, 404)
    let (alice_discard, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/discard-pending-comment",
      "csrf_token=\{alice_csrf}&pending_comment=\{bob_pending[0].id}",
      alice_cookie,
    )
    assert_eq(alice_discard.code, 404)

    // 3. Bob edits the first pending comment and discards the second.
    let (bob_edit, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/edit-pending-comment?tab=changes",
      "csrf_token=\{bob_csrf}&pending_comment=\{bob_pending[0].id}&body=Edited+first+pending+note",
      bob_cookie,
    )
    assert_eq(bob_edit.code, 303)
    let (bob_discard, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/discard-pending-comment?tab=changes",
      "csrf_token=\{bob_csrf}&pending_comment=\{bob_pending[1].id}",
      bob_cookie,
    )
    assert_eq(bob_discard.code, 303)
    let remaining = @collaboration.list_pending_merge_comments(
      pool, scope, bob, mr,
    )
    assert_eq(remaining.length(), 1)
    assert_eq(remaining[0].body, "Edited first pending note")

    // 4. Bob can still post a single immediate comment without publishing pending comments.
    let (single, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/inline-comment?tab=changes",
      make_inline_form(3, "Immediate+single+comment", ""),
      bob_cookie,
    )
    assert_eq(single.code, 303)
    let published_before_review = @collaboration.list_merge_discussions(
      pool, scope, alice, mr, 1L,
    )
    assert_eq(published_before_review.length(), 1)
    assert_eq(published_before_review[0].root.body, "Immediate single comment")
    assert_eq(
      @collaboration.list_pending_merge_comments(pool, scope, bob, mr).length(),
      1,
    )

    // 5. Bob adds one more pending comment and submits an approval review:
    // both pending comments publish atomically with the review decision.
    let (p3, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/inline-comment?tab=changes",
      make_inline_form(2, "Third+pending+note", "pending"),
      bob_cookie,
    )
    assert_eq(p3.code, 303)
    let (review_res, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/review?tab=changes",
      "csrf_token=\{bob_csrf}&base_sha=\{base_sha}&head_sha=\{head_sha}&target=master&target_sha=\{target_sha}&check_generation=\{mr.check_generation}&decision=approved&body=Looks+good",
      bob_cookie,
    )
    assert_eq(review_res.code, 303)
    assert_true(
      @collaboration.list_pending_merge_comments(pool, scope, bob, mr).is_empty(),
    )
    let published = @collaboration.list_merge_discussions(
      pool, scope, alice, mr, 1L,
    )
    assert_eq(published.length(), 4)
    let bodies = published.map(d => d.root.body)
    assert_true(bodies.contains("Immediate single comment"))
    assert_true(bodies.contains("Edited first pending note"))
    assert_true(bodies.contains("Third pending note"))
    assert_true(bodies.contains("Looks good"))
    assert_eq(@collaboration.merge_review_counts(pool, scope, mr).0, 1L)

    // 6. Comment-only review with an empty summary body succeeds when pending comments exist,
    // and discard-pending-review clears all pending comments.
    let (p4, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/inline-comment?tab=changes",
      make_inline_form(1, "Comment+review+only+note", "pending"),
      bob_cookie,
    )
    assert_eq(p4.code, 303)
    let (comment_review, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/review?tab=changes",
      "csrf_token=\{bob_csrf}&base_sha=\{base_sha}&head_sha=\{head_sha}&target=master&target_sha=\{target_sha}&check_generation=\{mr.check_generation}&decision=comment&body=",
      bob_cookie,
    )
    assert_eq(comment_review.code, 303)
    assert_eq(
      @collaboration.list_merge_discussions(pool, scope, alice, mr, 1L).length(),
      5,
    )
    // Now add one and discard all.
    let (p5, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/inline-comment?tab=changes",
      make_inline_form(1, "Will+discard+all", "pending"),
      bob_cookie,
    )
    assert_eq(p5.code, 303)
    let (discard_all, _) = @http_test.http_post_path_with_cookie(
      port,
      "\{url}/discard-pending-review?tab=changes",
      "csrf_token=\{bob_csrf}",
      bob_cookie,
    )
    assert_eq(discard_all.code, 303)
    assert_true(
      @collaboration.list_pending_merge_comments(pool, scope, bob, mr).is_empty(),
    )
  })
}
