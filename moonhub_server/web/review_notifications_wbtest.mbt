///|
async test "inbox requests enforce session CSRF recipient ownership and current repository access" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice_cookie = sessions.alice
    let bob_cookie = sessions.bob
    ignore(@db_test.add_bob_to_alice(pool))
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let git_dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "review",
        @gitops.branch_sha(git_dir, "master"),
        "review\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, git_dir, alice, "<script>Review</script>", "", "review", "master",
      false,
    )
    let (_, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice_cookie,
    )
    let csrf = @http_test.extract_attr(
      html, "action=\"/alice/demo/merge-requests/1/request-review\"", "value=\"",
    )
    let (no_token, _) = @http_test.http_post_path_with_cookie(
      port, "/alice/demo/merge-requests/1/request-review", "reviewer=2", alice_cookie,
    )
    assert_eq(no_token.code, 403)
    let (requested, body) = @http_test.http_post_path_with_cookie(
      port,
      "/alice/demo/merge-requests/1/request-review",
      "csrf_token=\{csrf}&reviewer=2",
      alice_cookie,
    )
    assert_eq(requested.code, 303, msg=body)
    let (count, value) = @http_test.http_get_path_with_cookie(
      port, "/-/notifications/count", bob_cookie,
    )
    assert_eq(count.code, 200)
    assert_eq(value, "1")
    let (inbox, html) = @http_test.http_get_path_with_cookie(
      port, "/-/notifications", bob_cookie,
    )
    assert_eq(inbox.code, 200)
    assert_eq(inbox.headers.get("cache-control"), Some("no-store"))
    assert_true(html.contains("&lt;script&gt;Review&lt;/script&gt;"))
    assert_true(!html.contains("<script>Review</script>"))
    assert_true(html.contains("Review requested"))
    let token = @http_test.extract_attr(html, "name=\"csrf_token\"", "value=\"")
    let item = @collaboration.inbox_items(pool, bob, "unread", 1L)[0]
    let (_, alice_inbox) = @http_test.http_get_path_with_cookie(
      port, "/-/notifications?settings=1", alice_cookie,
    )
    let alice_token = @http_test.extract_attr(
      alice_inbox, "name=\"csrf_token\"", "value=\"",
    )
    let (wrong_user, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/notifications/\{item.id}/read",
      "csrf_token=\{alice_token}",
      alice_cookie,
    )
    assert_eq(wrong_user.code, 404)
    let (read, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/notifications/\{item.id}/read",
      "csrf_token=\{token}",
      bob_cookie,
    )
    assert_eq(read.code, 303)
    assert_eq(
      read.headers.get("location"),
      Some("/alice/demo/merge-requests/1?activity=\{mr.range_activity_id}"),
    )
    let (_, count) = @http_test.http_get_path_with_cookie(
      port, "/-/notifications/count", bob_cookie,
    )
    assert_eq(count, "0")
    let (_, pending) = @http_test.http_get_path_with_cookie(
      port, "/-/notifications?filter=reviews", bob_cookie,
    )
    assert_true(pending.contains("&lt;script&gt;Review&lt;/script&gt;"))
    let subscription = @collaboration.thread_subscription(
      pool,
      bob,
      scope,
      mr.id,
      false,
    )
    let (mute, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/notifications/threads/\{subscription.id}",
      "csrf_token=\{token}&subscribed=0",
      bob_cookie,
    )
    assert_eq(mute.code, 303)
    let (settings, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/notifications/settings",
      "csrf_token=\{token}&email=on",
      bob_cookie,
    )
    assert_eq(settings.code, 303)
    assert_true(@collaboration.notification_email_enabled(pool, bob))
    let (bad_filter, _) = @http_test.http_get_path_with_cookie(
      port, "/-/notifications?filter=invalid", bob_cookie,
    )
    assert_eq(bad_filter.code, 400)
    ignore(@db_test.remove_bob_membership(pool))
    let (_, private) = @http_test.http_get_path_with_cookie(
      port, "/-/notifications?filter=all", bob_cookie,
    )
    assert_true(!private.contains("Review&lt;/script&gt;"))
    let (revoked, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/notifications/\{item.id}/read",
      "csrf_token=\{token}",
      bob_cookie,
    )
    assert_eq(revoked.code, 404)
    let (anonymous, _) = @http_test.http_get_path(port, "/-/notifications")
    assert_eq(anonymous.code, 303)
  })
}

///|
async test "removing and re-requesting a PR reviewer works via web form and API" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice_cookie = sessions.alice
    ignore(@db_test.add_bob_to_alice(pool))
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let git_dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "remove-reviewer-web",
        @gitops.branch_sha(git_dir, "master"),
        "review\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, git_dir, alice, "Manage reviewers", "", "remove-reviewer-web",
      "master", false,
    )
    let (_, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice_cookie,
    )
    let csrf = @http_test.extract_attr(
      html, "action=\"/alice/demo/merge-requests/1/request-review\"", "value=\"",
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        "/alice/demo/merge-requests/1/request-review",
        "csrf_token=\{csrf}&reviewer=\{bob.id.0}",
        alice_cookie,
      ).0.code,
      303,
    )
    let (_, with_reviewer) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/merge-requests/1", alice_cookie,
    )
    assert_true(
      with_reviewer.contains(
        "action=\"/alice/demo/merge-requests/1/remove-reviewer\"",
      ),
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        "/alice/demo/merge-requests/1/remove-reviewer",
        "csrf_token=\{csrf}&reviewer=\{bob.id.0}",
        alice_cookie,
      ).0.code,
      303,
    )
    assert_true(
      @collaboration.review_requests(pool, alice, scope, mr).is_empty(),
    )
    // Re-requesting a previously removed reviewer increments generation cleanly.
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        "/alice/demo/merge-requests/1/request-review",
        "csrf_token=\{csrf}&reviewer=\{bob.id.0}",
        alice_cookie,
      ).0.code,
      303,
    )
    let requested = @collaboration.review_requests(pool, alice, scope, mr)
    assert_eq(requested.length(), 1)
    assert_eq(requested[0].request_round.0, 2L)
    // Native API remove-reviewer removes the slot cleanly.
    let (api_status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/remove-reviewer",
      write,
      Some({ "reviewer": bob.id.0.to_string() }),
      prefix="/-/api/v1",
    )
    assert_eq(api_status, 200)
    assert_true(
      @collaboration.review_requests(pool, alice, scope, mr).is_empty(),
    )
  })
}
