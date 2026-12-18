///|
async test "issues preserve authors assignees and reject stale edits" {
  @test_support.with_ssh_test_db(pool => {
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
    @test_support.assert_foreign_keys_valid(pool)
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
    let relation : Int64 = pool.with_client(client => {
      client
      .query_one("SELECT issue_id FROM merge_request WHERE id = ?", params=[
        mr.id,
      ])
      .get_name("issue_id")
    })
    assert_eq(relation, require_issue(pool, scope, issue).id.0)
    enqueue_merge(pool, scope, alice, mr, mr.version)
    assert_true(run_next_merge_job(pool, root))
    assert_eq(require_issue(pool, scope, issue).status, "open")
  })
}

///|
async test "read-only repository viewers cannot create issues or submit reviews" {
  @test_support.with_ssh_test_db(pool => {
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
  @test_support.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let original = "a".repeat(64)
    let rejected = "b".repeat(64)
    pool.with_client(client => {
      for id in [original, rejected] {
        ignore(
          client.execute(
            "INSERT INTO attachment(id,repository_id,uploader_id,filename,media_type,byte_size,sha256,ready) VALUES(?,1,1,'image.png','image/png',42,'digest',1)",
            params=[id],
          ),
        )
      }
      client.batch_execute(
        "ALTER TABLE attachment_reference ADD CONSTRAINT reject_link CHECK (attachment_id <> '\{rejected}')",
      )
    })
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
      err => assert_true(err.to_string().contains("reject_link"))
    } noraise {
      _ => fail("attachment constraint was bypassed")
    }
    let after = require_issue(pool, scope, number)
    assert_eq(after.title, before.title)
    assert_eq(after.description, before.description)
    assert_eq(after.edit_version, before.edit_version)
    assert_eq(list_issue_activity(pool, after, 1L).length(), activity.length())
    pool.with_client(client => {
      let row = client.query_one(
        "SELECT attachment_id FROM attachment_reference WHERE issue_id=?",
        params=[before.id],
      )
      assert_eq((row.get_name("attachment_id") : String), original)
    })
  })
}
