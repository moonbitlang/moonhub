///|
async test "issues preserve authors assignees and reject stale edits" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let number = create_issue(
      pool,
      scope,
      alice,
      "A real issue",
      "Description",
      Some(alice.id),
    )
    assert_eq(number.0, 1L)
    let issue = require_issue(pool, scope, number)
    assert_eq(issue.author_id, alice.id)
    assert_eq(issue.assignee_id, Some(alice.id))
    try
      ignore(
        mutate_issue(
          pool,
          scope,
          bob,
          issue.number,
          Edit(EditVersion::new(1L), {
            title: Some("Hijack"),
            description: Some(""),
            assignee: Clear,
          }),
        ),
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("nonmember edited an issue")
    }
    ignore(
      mutate_issue(
        pool,
        scope,
        admin,
        issue.number,
        Edit(EditVersion::new(1L), {
          title: Some("Updated"),
          description: Some("New description"),
          assignee: Clear,
        }),
      ),
    )
    let latest = require_issue(pool, scope, number)
    assert_eq(latest.edit_version.0, 2L)
    assert_eq(latest.title, "Updated")
    assert_eq(latest.author_id, alice.id)
    assert_eq(latest.assignee_id, None)
    try
      ignore(
        mutate_issue(
          pool,
          scope,
          alice,
          latest.number,
          Edit(EditVersion::new(1L), {
            title: Some("Stale"),
            description: Some(""),
            assignee: Clear,
          }),
        ),
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale form overwrote newer issue content")
    }
    assert_eq(require_issue(pool, scope, number).title, "Updated")
    ignore(
      mutate_issue(
        pool,
        scope,
        alice,
        latest.number,
        Close(EditVersion::new(2L)),
      ),
    )
    let closed = require_issue(pool, scope, number)
    assert_eq(closed.status, "closed")
    ignore(
      mutate_issue(
        pool,
        scope,
        alice,
        closed.number,
        Reopen(closed.edit_version),
      ),
    )
    assert_eq(require_issue(pool, scope, number).status, "open")
    try
      create_issue(pool, scope, alice, "Wrong assignee", "", Some(bob.id))
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("assigned an outsider")
    }
    assert_eq(create_issue(pool, scope, alice, "Second", "", None).0, 2L)
  })
}

///|
async test "issues link only to merge requests in the same repository" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let other = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "public",
    })
    let issue = create_issue(pool, scope, alice, "Track work", "", None)
    ignore(create_issue(pool, other, alice, "Other repo", "", None))
    let git_dir = "\{root}/alice/demo.git"
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "fix",
        @gitops.branch_sha(git_dir, "master"),
        "Fix\n",
      ),
    )
    let mr = create_merge_request(
      pool,
      scope,
      git_dir,
      alice,
      "Fix tracked work",
      "",
      "fix",
      "master",
      false,
      issue~,
    )
    assert_eq(mr.issue_number, issue.0)
    let relation : Int64 = @db_test.linked_issue_id(pool, mr.id)
    assert_eq(relation, require_issue(pool, scope, issue).id.0)
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    assert_true(run_next_merge_job(pool, root))
    assert_eq(require_issue(pool, scope, issue).status, "open")
  })
}

///|
async test "read-only repository viewers cannot create issues or submit reviews" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, bob, {
      owner: "alice",
      name: "public",
    })
    let number = create_issue(pool, scope, alice, "Public issue", "", None)
    assert_eq(require_issue(pool, scope, number).title, "Public issue")
    try create_issue(pool, scope, bob, "Not allowed", "", None) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("read-only viewer created an issue")
    }
    let issue = require_issue(pool, scope, number)
    try
      ignore(
        mutate_issue(
          pool,
          scope,
          bob,
          issue.number,
          Comment(CommentBody("Not allowed")),
        ),
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("read-only viewer commented")
    }
  })
}

///|
async test "failed replacement of issue attachment rolls back edit and prior references" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let original = "a".repeat(64)
    let rejected = "b".repeat(64)
    {
      for id in [original, rejected] {
        ignore(@db_test.seed_issue_attachment(pool, id))
      }
      @db_test.reject_attachment_link(pool, rejected)
    }
    let body = "![original](/alice/demo/attachments/\{original})"
    let number = create_issue(pool, scope, actor, "Original", body, None)
    let before = require_issue(pool, scope, number)
    let activity = list_issue_activity(pool, before, 1L)
    try
      ignore(
        mutate_issue(
          pool,
          scope,
          actor,
          number,
          Edit(before.edit_version, {
            title: Some("Changed"),
            description: Some(
              "![replacement](/alice/demo/attachments/\{rejected})",
            ),
            assignee: Unchanged,
          }),
        ),
      )
    catch {
      err => {
        let detail = @db_test.server_error_details(err)
        assert_eq(detail.sqlstate, Some("23514"))
        assert_true(detail.message.contains("reject_link"))
      }
    } noraise {
      _ => fail("attachment constraint was bypassed")
    }
    let after = require_issue(pool, scope, number)
    assert_eq(after.title, before.title)
    assert_eq(after.description, before.description)
    assert_eq(after.edit_version, before.edit_version)
    assert_eq(list_issue_activity(pool, after, 1L).length(), activity.length())
    let row = @db_test.issue_attachment_ids(pool, before.id)
    assert_eq((row.attachment_id : String), original)
  })
}

///|
async test "concurrent issue writers progress while the same repository is scheduling" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    pool.with_transaction(holder => {
      holder.lock(Schedule(scope.id.0))
      @async.with_timeout(5000, () => {
        @async.with_task_group(group => {
          let one = group.spawn(() => {
            create_issue(pool, scope, alice, "One", "", None)
          })
          let two = group.spawn(() => {
            create_issue(pool, scope, alice, "Two", "", None)
          })
          let numbers = [one.wait().0, two.wait().0]
          numbers.sort()
          assert_eq(numbers, [1L, 2L])
        })
      })
    })
  })
}

///|
async test "rolled back numbers are available but deleted issues leave a high water mark" {
  @db_test.with_ssh_test_db(pool => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    pool.with_transaction(tx => {
      assert_eq(@store.next_issue(tx, scope.id).number.0, 1L)
      raise @domain.BadRequest(message="fixture rollback")
    }) catch {
      @domain.BadRequest(message="fixture rollback") => ()
      err => raise err
    }
    assert_eq(create_issue(pool, scope, alice, "One", "", None).0, 1L)
    assert_eq(@db_test.delete_issue_number(pool, scope.id, 1L), 1)
    assert_eq(create_issue(pool, scope, alice, "Two", "", None).0, 2L)
  })
}
