///|
async test "comment deletion is scoped reversible and cannot change review decisions" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "comments", base, "comments\n"))
    let mr = create_merge_request(
      pool, scope, dir, alice, "Comments", "", "comments", "master", false,
    )
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))
    submit_merge_comment(pool, alice, mr, "Redundant text")
    let comment = list_merge_activity(pool, mr, 1L)[0]
    assert_eq(comment.actor_id, Some(alice.id))
    try
      set_merge_comment_deleted(pool, scope, bob, mr, comment.id, 1L, true)
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("member deleted another author's comment")
    }
    try
      set_merge_comment_deleted(pool, scope, alice, mr, comment.id, 2L, true)
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("wrong comment revision accepted")
    }
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr.number,
      observed_range(mr),
      Approve("Reviewed"),
    )
    let approval = list_merge_activity(pool, mr, 1L)[0]
    try
      set_merge_comment_deleted(pool, scope, admin, mr, approval.id, 1L, true)
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("approval activity deleted")
    }
    set_merge_comment_deleted(pool, scope, alice, mr, comment.id, 1L, true)
    set_merge_comment_deleted(pool, scope, alice, mr, comment.id, 1L, true)
    let deleted = list_merge_activity(pool, mr, 1L)[1]
    assert_eq(deleted.id, comment.id)
    assert_eq(deleted.kind, "comment_deleted")
    assert_eq(deleted.body, "")
    {
      let body : String = @db_test.comment_body(pool, comment.id)
      assert_eq(body, "")
      let count : Int64 = @db_test.comment_audit_count(pool)
      assert_eq(count, 1L)
    }
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)
    set_merge_comment_deleted(pool, scope, admin, mr, comment.id, 1L, false)
    let restored = list_merge_activity(pool, mr, 1L)[1]
    assert_eq(restored.body, "Redundant text")
    assert_eq(restored.kind, "comment")
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)
    // Use the comment revision even after the MR has advanced or closed.
    ignore(@test_support.merge_test_commit(dir, "comments", base, "updated\n"))
    let latest = refresh_merge_request(pool, scope, dir, mr)
    assert_true(latest.range_activity_id != mr.range_activity_id)
    set_merge_comment_deleted(pool, scope, alice, latest, comment.id, 1L, true)
    edit_merge_request(pool, scope, alice, latest, Close(dir))
    let closed = require_merge_request(pool, scope, mr.number)
    set_merge_comment_deleted(pool, scope, alice, closed, comment.id, 1L, false)
    assert_eq(
      list_merge_activity(pool, closed, 1L)
      .iter()
      .find_first(item => item.id == comment.id)
      .unwrap().body,
      "Redundant text",
    )
    ignore(@test_support.merge_test_commit(dir, "other", base, "other\n"))
    let other = create_merge_request(
      pool, scope, dir, alice, "Other", "", "other", "master", false,
    )
    try
      set_merge_comment_deleted(pool, scope, alice, other, comment.id, 1L, true)
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("cross-MR deletion accepted")
    }
  })
}

///|
async test "authors can edit published comments while preserving anchors replies and version checks" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(
      dir, "edit-comment", base, "line one\nline two\n",
    )
    let mr = create_merge_request(
      pool, scope, dir, alice, "Edit comments", "", "edit-comment", "master", false,
    )
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))
    let prepared = prepare_anchored_merge_discussion(
      pool,
      scope,
      alice,
      mr,
      dir,
      Coordinates(base, head, "master", Some(base)),
      None,
      "README.md",
      "new",
      1L,
      1L,
      "Initial inline note",
    )
    let discussion_id = create_prepared_merge_discussion(
      pool, scope, alice, mr, prepared,
    )
    let reply_id = reply_merge_discussion(
      pool, scope, bob, mr, discussion_id, "Follow-up reply",
    )
    // Non-authors (even team administrators) cannot edit another author's comment.
    for other in [bob, admin] {
      try
        edit_merge_comment(
          pool, scope, other, mr, discussion_id, 1L, "Unauthorized edit",
        )
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("non-author edited another user's comment")
      }
    }
    // Empty body and invalid attachment URLs are rejected.
    for bad in ["   ", "Broken [file](/alice/demo/attachments/missing)"] {
      try
        edit_merge_comment(pool, scope, alice, mr, discussion_id, 1L, bad)
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("invalid edited comment body accepted")
      }
    }
    // Wrong version raises StaleVersion.
    try
      edit_merge_comment(
        pool, scope, alice, mr, discussion_id, 2L, "Stale edit",
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale comment version accepted")
    }
    // Author edits the anchored inline root comment: ID, anchor, and replies stay intact.
    edit_merge_comment(
      pool, scope, alice, mr, discussion_id, 1L, "Updated inline note",
    )
    let updated = merge_discussion(pool, scope, alice, mr, discussion_id)
    assert_eq(updated.id, discussion_id)
    assert_eq(updated.root.body, "Updated inline note")
    assert_eq(updated.root.version, 1L)
    assert_true(updated.anchor is Some(_))
    assert_eq(updated.reply_count, 1L)
    assert_eq(updated.replies[0].id, reply_id)
    assert_eq(updated.replies[0].body, "Follow-up reply")
    // Reply author can edit their own reply.
    edit_merge_comment(pool, scope, bob, mr, reply_id, 1L, "Edited reply")
    let after_reply = merge_discussion(pool, scope, alice, mr, discussion_id)
    assert_eq(after_reply.replies[0].body, "Edited reply")
    assert_eq(after_reply.replies[0].version, 1L)
    // Review decisions and deleted comments cannot be edited.
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr.number,
      observed_range(mr),
      Approve("Looks good"),
    )
    let approval = list_merge_activity(pool, mr, 1L)[0]
    try
      edit_merge_comment(pool, scope, admin, mr, approval.id, 1L, "Tampered")
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("review decision activity was edited")
    }
    set_merge_comment_deleted(pool, scope, alice, mr, discussion_id, 1L, true)
    try
      edit_merge_comment(pool, scope, alice, mr, discussion_id, 1L, "Revived")
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("deleted comment was edited")
    }
  })
}

///|
async test "conversation comments do not move last_review_sha baseline while formal Comment reviews do" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let commit_a = @test_support.merge_test_commit(
      dir, "baseline-feature", base, "commit A\n",
    )
    let mr = create_merge_request(
      pool, scope, dir, alice, "Baseline check", "", "baseline-feature", "master",
      false,
    )
    request_merge_review(pool, alice, scope, mr, admin.id)
    // Before any review, posting an ordinary conversation comment leaves last_review_sha absent.
    assert_eq(last_review_sha(pool, mr, admin), None)
    submit_merge_comment(pool, admin, mr, "Quick question before reviewing")
    assert_eq(last_review_sha(pool, mr, admin), None)
    // Submit a formal review on commit A -> baseline becomes commit A.
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr.number,
      observed_range(mr),
      Comment("Reviewed commit A"),
    )
    assert_eq(last_review_sha(pool, mr, admin), Some(commit_a))
    // Push commit B and re-request review.
    let commit_b = @test_support.merge_test_commit(
      dir, "baseline-feature", commit_a, "commit B\n",
    )
    let mr_b = refresh_merge_request(pool, scope, dir, mr)
    assert_eq(mr_b.head_sha, Some(commit_b))
    request_merge_review(pool, alice, scope, mr_b, admin.id)
    // Posting an ordinary conversation comment on B must NOT advance baseline from A to B.
    submit_merge_comment(pool, admin, mr_b, "Follow-up chat on commit B")
    assert_eq(last_review_sha(pool, mr_b, admin), Some(commit_a))
    assert_true(review_requests(pool, alice, scope, mr_b)[0].pending)
    // Submitting a formal Comment review on B advances baseline to B and completes the request
    // without adding an approval.
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr_b.number,
      observed_range(mr_b),
      Comment("Formal comment review on B"),
    )
    assert_eq(last_review_sha(pool, mr_b, admin), Some(commit_b))
    assert_false(review_requests(pool, alice, scope, mr_b)[0].pending)
    assert_eq(merge_review_counts(pool, scope, mr_b), (0L, 0L))
  })
}
