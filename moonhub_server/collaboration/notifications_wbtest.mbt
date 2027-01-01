///|
async test "review requests are idempotent across source pushes and separate from the merge gate" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, alice, repo)
    let git_dir = repo.git_dir(root)
    let base = @gitops.branch_sha(git_dir, "master")
    let first = @test_support.merge_test_commit(
      git_dir, "review", base, "first\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Review me", "", "review", "master", false,
    )
    for reviewer in [alice.id, bob.id] {
      try request_merge_review(pool, alice, scope, mr, reviewer) catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted author or outsider as reviewer")
      }
    }
    request_merge_review(pool, alice, scope, mr, admin.id)
    request_merge_review(pool, alice, scope, mr, admin.id)
    assert_eq(inbox_items(pool, admin, "unread", 1L).length(), 1)
    assert_eq(inbox_items(pool, admin, "reviews", 1L).length(), 1)
    assert_eq(unread_notification_count(pool, alice), 0L)
    assert_eq(merge_review_counts(pool, scope, mr).0, 0L)
    submit_merge_comment(pool, admin, mr, "A question")
    assert_eq(inbox_items(pool, admin, "reviews", 1L).length(), 1)
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      RequestChanges("Please fix"),
    )
    assert_true(inbox_items(pool, admin, "reviews", 1L).is_empty())
    assert_true(
      inbox_items(pool, alice, "unread", 1L)
      .iter()
      .any(item => item.kind == "changes_requested"),
    )
    assert_eq(merge_review_counts(pool, scope, mr).1, 1L)
    request_merge_review(pool, alice, scope, mr, admin.id)
    assert_eq(merge_review_counts(pool, scope, mr).1, 1L)
    let second = @test_support.merge_test_commit(
      git_dir, "review", first, "second\n",
    )
    record_comparison_test_push(pool, scope, alice, "review", first, second)
    assert_true(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    assert_true(
      !refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    let latest = require_merge_request(pool, scope, mr.number)
    assert_true(latest.range_activity_id != mr.range_activity_id)
    assert_eq(
      review_requests(pool, alice, scope, latest)[0].request_round.0,
      2L,
    )
    let count = unread_notification_count(pool, admin)
    ignore(refresh_merge_request(pool, scope, git_dir, latest))
    assert_eq(unread_notification_count(pool, admin), count)
    // A pending request follows the reviewer and PR across pushes.
    request_merge_review(pool, alice, scope, mr, admin.id)
    assert_eq(
      review_requests(pool, alice, scope, latest)[0].request_round.0,
      2L,
    )
    assert_eq(unread_notification_count(pool, admin), count)
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      latest.number,
      observed_range(latest),
      Approve(""),
    )
    assert_true(inbox_items(pool, admin, "reviews", 1L).is_empty())
    enqueue_merge(
      pool,
      scope,
      git_dir,
      alice,
      latest.number,
      observed_merge(latest),
    )
    assert_true(run_next_merge_job(pool, root))
    assert_true(
      inbox_items(pool, admin, "unread", 1L)
      .iter()
      .any(item => item.kind == "merged"),
    )
    assert_true(!run_next_merge_job(pool, root))
    let items = inbox_items(pool, admin, "all", 1L)
    assert_eq(items.filter(item => item.kind == "merged").length(), 1)
  })
}

///|
async test "subscriptions mute ordinary activity but direct assignments still notify" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    ignore(@db_test.add_bob_to_alice(pool))
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let number = create_issue(pool, scope, alice, "Assigned", "", Some(bob.id))
    let issue = require_issue(pool, scope, number)
    assert_eq(inbox_items(pool, bob, "assigned", 1L).length(), 1)
    assert_eq(inbox_items(pool, bob, "unread", 1L)[0].kind, "assigned")
    let subscription = thread_subscription(pool, bob, scope, issue.id.0, true)
    ignore(set_thread_subscription(pool, bob, subscription.id, false))
    let before = unread_notification_count(pool, bob)
    ignore(
      mutate_issue(
        pool,
        scope,
        alice,
        issue.number,
        Comment(CommentBody("Muted reply")),
      ),
    )
    assert_eq(unread_notification_count(pool, bob), before)
    ignore(
      mutate_issue(
        pool,
        scope,
        alice,
        issue.number,
        Edit(EditVersion::new(1L), {
          title: Some("Assigned"),
          description: Some(""),
          assignee: Clear,
        }),
      ),
    )
    let issue = require_issue(pool, scope, number)
    ignore(
      mutate_issue(
        pool,
        scope,
        alice,
        issue.number,
        Edit(issue.edit_version, {
          title: Some("Assigned"),
          description: Some(""),
          assignee: Set(bob.id),
        }),
      ),
    )
    assert_eq(unread_notification_count(pool, bob), before + 1L)
    let issue = require_issue(pool, scope, number)
    ignore(
      mutate_issue(
        pool,
        scope,
        bob,
        issue.number,
        Comment(CommentBody("My reply")),
      ),
    )
    assert_true(
      !thread_subscription(pool, bob, scope, issue.id.0, true).subscribed,
    )
    assert_eq(unread_notification_count(pool, bob), before + 1L)
    let item = inbox_items(pool, bob, "unread", 1L)[0]
    try mark_notification_read(pool, alice, item.id) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("read someone else's notification")
    }
    ignore(mark_notification_read(pool, bob, item.id))
    assert_eq(unread_notification_count(pool, bob), before)
    mark_all_notifications_read(pool, bob, item.id)
    assert_eq(unread_notification_count(pool, bob), 0L)
    assert_eq(inbox_items(pool, bob, "assigned", 1L).length(), 1)
    ignore(@db_test.remove_bob_membership(pool))
    assert_true(inbox_items(pool, bob, "all", 1L).is_empty())
    assert_true(inbox_items(pool, bob, "assigned", 1L).is_empty())
    try set_thread_subscription(pool, bob, subscription.id, true) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("subscribed after access revocation")
    }
  })
}

///|
async test "notification transaction rollback pagination and read watermark" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let number = create_issue(pool, scope, alice, "Pagination", "", None)
    let issue = require_issue(pool, scope, number)
    let thread = thread_subscription(pool, admin, scope, issue.id.0, true)
    ignore(set_thread_subscription(pool, admin, thread.id, true))
    for i in 0..<55 {
      ignore(
        mutate_issue(
          pool,
          scope,
          alice,
          issue.number,
          Comment(CommentBody("Reply \{i}")),
        ),
      )
    }
    let first = inbox_items(pool, admin, "unread", 1L)
    assert_eq(first.length(), 51)
    assert_eq(inbox_items(pool, admin, "unread", 2L).length(), 5)
    let watermark = first[0].id
    ignore(
      mutate_issue(
        pool,
        scope,
        alice,
        issue.number,
        Comment(CommentBody("New arrival")),
      ),
    )
    mark_all_notifications_read(pool, admin, watermark)
    assert_eq(unread_notification_count(pool, admin), 1L)
    @db_test.reject_notifications(pool)
    let before = list_issue_activity(pool, issue, 1L).length()
    try
      ignore(
        mutate_issue(
          pool,
          scope,
          alice,
          issue.number,
          Comment(CommentBody("Rollback")),
        ),
      )
    catch {
      _ => ()
    } noraise {
      _ => fail("notification failure did not roll back")
    }
    assert_eq(list_issue_activity(pool, issue, 1L).length(), before)
    assert_eq(unread_notification_count(pool, admin), 1L)
  })
}

///|
async test "check notifications are current deduplicated and never replay obsolete results" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let git_dir = scope.repo.git_dir(root)
    let first = @test_support.merge_test_commit(
      git_dir,
      "checks",
      @gitops.branch_sha(git_dir, "master"),
      "checks\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Checks", "", "checks", "master", false,
    )
    ignore(@db_test.seed_merge_check(pool, mr.id))
    assert_eq(
      inbox_items(pool, alice, "unread", 1L)[0].kind,
      "checks_awaiting_approval",
    )
    {
      ignore(@db_test.fail_merge_checks(pool))
      ignore(@db_test.fail_merge_checks(pool))
    }
    assert_eq(
      inbox_items(pool, alice, "unread", 1L)
      .filter(item => item.kind == "checks_failed")
      .length(),
      1,
    )
    ignore(
      @test_support.merge_test_commit(git_dir, "checks", first, "new checks\n"),
    )
    ignore(refresh_merge_request(pool, scope, git_dir, mr))
    let before = unread_notification_count(pool, alice)
    ignore(@db_test.time_out_merge_checks(pool))
    assert_eq(unread_notification_count(pool, alice), before)
  })
}

///|
async test "an administrator requesting review participates in the subsequent discussion" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    ignore(@db_test.add_bob_to_alice(pool))
    let git_dir = scope.repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "manager-review",
        @gitops.branch_sha(git_dir, "master"),
        "review\n",
      ),
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Delegated review", "", "manager-review", "master",
      false,
    )
    request_merge_review(pool, alice, scope, mr, bob.id)
    submit_merge_review(
      pool,
      scope,
      git_dir,
      bob,
      mr.number,
      observed_range(mr),
      Approve("First review"),
    )
    assert_true(
      !thread_subscription(pool, admin, scope, mr.id, false).subscribed,
    )
    request_merge_review(pool, admin, scope, mr, bob.id)
    assert_true(
      thread_subscription(pool, admin, scope, mr.id, false).subscribed,
    )
    assert_eq(unread_notification_count(pool, admin), 0L)
    submit_merge_review(
      pool,
      scope,
      git_dir,
      bob,
      mr.number,
      observed_range(mr),
      Approve("Reviewed"),
    )
    assert_eq(inbox_items(pool, admin, "unread", 1L)[0].kind, "approved")
    assert_eq(inbox_items(pool, alice, "unread", 1L)[0].kind, "approved")
  })
}

///|
async test "removing a reviewer stops push reactivation and preserves submitted approvals" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    ignore(@db_test.add_bob_to_alice(pool))
    let scope = @repository.repository_scope(pool, alice, repo)
    let git_dir = repo.git_dir(root)
    let base = @gitops.branch_sha(git_dir, "master")
    let first = @test_support.merge_test_commit(
      git_dir, "remove-rev", base, "first\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Remove reviewer", "", "remove-rev", "master",
      false,
    )
    request_merge_review(pool, alice, scope, mr, admin.id)
    assert_eq(review_requests(pool, alice, scope, mr).length(), 1)
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      Approve("Looks good"),
    )
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)
    // Non-author non-manager contributor cannot remove reviewers.
    try remove_merge_review_request(pool, bob, scope, mr, admin.id) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("ordinary contributor removed a reviewer")
    }
    remove_merge_review_request(pool, alice, scope, mr, admin.id)
    assert_true(review_requests(pool, alice, scope, mr).is_empty())
    // Submitted approval remains intact after removing the review request slot.
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)
    // Pushing a new commit does not automatically re-invite the removed reviewer.
    let second = @test_support.merge_test_commit(
      git_dir, "remove-rev", first, "second\n",
    )
    record_comparison_test_push(pool, scope, alice, "remove-rev", first, second)
    assert_true(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    let latest = require_merge_request(pool, scope, mr.number)
    assert_true(review_requests(pool, alice, scope, latest).is_empty())
    assert_true(inbox_items(pool, admin, "reviews", 1L).is_empty())
    // Removing an absent reviewer is idempotent.
    remove_merge_review_request(pool, alice, scope, latest, admin.id)
  })
}

///|
async test "formal comment review completes review request without approving or blocking while conversation comments leave it pending" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    let git_dir = repo.git_dir(root)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(
      @test_support.merge_test_commit(
        git_dir, "comment-review-req", base, "first\n",
      ),
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Formal comment review", "", "comment-review-req",
      "master", false,
    )
    request_merge_review(pool, alice, scope, mr, admin.id)
    assert_eq(review_requests(pool, alice, scope, mr).length(), 1)
    assert_true(review_requests(pool, alice, scope, mr)[0].pending)
    assert_eq(inbox_items(pool, admin, "reviews", 1L).length(), 1)

    // Ordinary discussion comment keeps the review request pending.
    submit_merge_comment(pool, admin, mr, "Quick question on the timeline")
    assert_true(review_requests(pool, alice, scope, mr)[0].pending)
    assert_eq(inbox_items(pool, admin, "reviews", 1L).length(), 1)

    // Formal Comment review completes the review request without counting as approval or changes requested.
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      Comment("Reviewed with non-blocking feedback"),
    )
    let after_formal = review_requests(pool, alice, scope, mr)
    assert_eq(after_formal.length(), 1)
    assert_false(after_formal[0].pending)
    assert_true(inbox_items(pool, admin, "reviews", 1L).is_empty())
    let (approvals, changes_requested) = merge_review_counts(pool, scope, mr)
    assert_eq(approvals, 0L)
    assert_eq(changes_requested, 0L)

    // Author can re-request review after the formal Comment review completed it.
    request_merge_review(pool, alice, scope, mr, admin.id)
    let rerequested = review_requests(pool, alice, scope, mr)
    assert_eq(rerequested.length(), 1)
    assert_true(rerequested[0].pending)
    assert_eq(rerequested[0].request_round.0, 2L)
    assert_eq(inbox_items(pool, admin, "reviews", 1L).length(), 1)
  })
}
