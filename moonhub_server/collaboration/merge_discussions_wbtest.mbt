///|
async test "discussion lifecycle preserves old revisions replies reviews and subscriptions" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "discussions", base, "first\n"))
    let mr = create_merge_request(
      pool, scope, dir, alice, "Discussions", "", "discussions", "master", false,
    )
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr.number,
      observed_range(mr),
      RequestChanges("Please fix this"),
    )
    let discussion = list_merge_discussions(pool, scope, alice, mr, 1L)[0]
    assert_eq(discussion.id, discussion.root.id)
    assert_eq(discussion.state_version.0, 1L)
    assert_false(discussion.resolved)
    assert_true(discussion.can_resolve)
    assert_false(
      merge_discussion(pool, scope, bob, mr, discussion.id).can_resolve,
    )
    try
      set_merge_discussion_resolved(
        pool,
        scope,
        bob,
        mr,
        discussion.id,
        Resolve(@ids.DiscussionStateVersion::new(1L)),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("unrelated contributor resolved discussion")
    }
    ignore(
      set_thread_subscription(
        pool,
        alice,
        thread_subscription(pool, alice, scope, mr.id, false).id,
        false,
      ),
    )
    let watermark = inbox_items(pool, alice, "all", 1L)
      .get(0)
      .map(item => item.id)
      .unwrap_or(0L)
    let reply = reply_merge_discussion(
      pool,
      scope,
      bob,
      mr,
      discussion.id,
      "Fixed",
    )
    assert_true(reply > discussion.id)
    assert_true(thread_subscription(pool, bob, scope, mr.id, false).subscribed)
    assert_false(
      inbox_items(pool, alice, "all", 1L).any(item => item.id > watermark),
    )
    ignore(
      set_thread_subscription(
        pool,
        alice,
        thread_subscription(pool, alice, scope, mr.id, false).id,
        true,
      ),
    )
    set_merge_discussion_resolved(
      pool,
      scope,
      admin,
      mr,
      discussion.id,
      Resolve(@ids.DiscussionStateVersion::new(1L)),
    )
    let resolved = merge_discussion(pool, scope, alice, mr, discussion.id)
    assert_true(resolved.resolved)
    assert_eq(resolved.state_version.0, 2L)
    assert_true(!resolved.state_actor.is_empty())
    assert_true(!resolved.state_changed_at.is_empty())
    assert_eq(unresolved_merge_discussions(pool, scope, alice, mr), 0L)
    assert_eq(merge_review_counts(pool, scope, mr).1, 1L)
    assert_true(
      inbox_items(pool, alice, "all", 1L).any(item => {
        item.kind == "discussion_resolved"
      }),
    )
    try
      set_merge_discussion_resolved(
        pool,
        scope,
        alice,
        mr,
        discussion.id,
        Reopen(@ids.DiscussionStateVersion::new(1L)),
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale state version accepted")
    }
    set_merge_discussion_resolved(
      pool,
      scope,
      alice,
      mr,
      discussion.id,
      Resolve(@ids.DiscussionStateVersion::new(2L)),
    )
    assert_eq(
      merge_discussion(pool, scope, alice, mr, discussion.id).state_version.0,
      2L,
    )
    ignore(
      reply_merge_discussion(pool, scope, alice, mr, discussion.id, "Thanks"),
    )
    assert_true(
      merge_discussion(pool, scope, alice, mr, discussion.id).resolved,
    )
    assert_eq(
      list_merge_discussions(pool, scope, alice, mr, 1L, filter="resolved").length(),
      1,
    )
    assert_true(
      list_merge_discussions(pool, scope, alice, mr, 1L, filter="unresolved").is_empty(),
    )
    set_merge_discussion_resolved(
      pool,
      scope,
      alice,
      mr,
      discussion.id,
      Reopen(@ids.DiscussionStateVersion::new(2L)),
    )
    assert_eq(
      merge_discussion(pool, scope, alice, mr, discussion.id).state_version.0,
      3L,
    )
    assert_eq(unresolved_merge_discussions(pool, scope, alice, mr), 1L)
    assert_true(
      inbox_items(pool, admin, "all", 1L).any(item => {
        item.kind == "discussion_reopened"
      }),
    )
    ignore(
      @test_support.merge_test_commit(dir, "discussions", base, "second\n"),
    )
    let latest = refresh_merge_request(pool, scope, dir, mr)
    assert_true(latest.range_activity_id != mr.range_activity_id)
    ignore(
      reply_merge_discussion(
        pool,
        scope,
        bob,
        latest,
        discussion.id,
        "Old version reply",
      ),
    )
    let old = merge_discussion(pool, scope, alice, latest, discussion.id)
    assert_eq(old.replies.last().unwrap().version, 1L)
    assert_eq(old.reply_count, 3L)
    assert_eq(latest.edit_version, mr.edit_version)
    // A deleted root remains a stable discussion; deleting replies preserves their place.
    submit_merge_comment(pool, alice, latest, "Root comment")
    let plain = list_merge_discussions(pool, scope, alice, latest, 1L)[0]
    let reply = reply_merge_discussion(
      pool,
      scope,
      bob,
      latest,
      plain.id,
      "Survives deletion",
    )
    set_merge_comment_deleted(
      pool,
      scope,
      alice,
      latest,
      plain.id,
      latest.range_activity_id,
      true,
    )
    assert_eq(
      merge_discussion(pool, scope, alice, latest, plain.id).root.body,
      "",
    )
    assert_eq(
      merge_discussion(pool, scope, alice, latest, plain.id).replies[0].body,
      "Survives deletion",
    )
    set_merge_comment_deleted(
      pool,
      scope,
      bob,
      latest,
      reply,
      latest.range_activity_id,
      true,
    )
    assert_eq(
      merge_discussion(pool, scope, alice, latest, plain.id).replies[0].kind,
      "comment_deleted",
    )
    set_merge_comment_deleted(
      pool,
      scope,
      alice,
      latest,
      plain.id,
      latest.range_activity_id,
      false,
    )
    assert_eq(
      merge_discussion(pool, scope, alice, latest, plain.id).root.body,
      "Root comment",
    )
    edit_merge_request(pool, scope, alice, latest, Close(dir))
    let closed = require_merge_request(pool, scope, mr.number)
    ignore(
      reply_merge_discussion(
        pool,
        scope,
        bob,
        closed,
        discussion.id,
        "Closed MR reply",
      ),
    )
    set_merge_discussion_resolved(
      pool,
      scope,
      alice,
      closed,
      discussion.id,
      Resolve(@ids.DiscussionStateVersion::new(3L)),
    )
    assert_true(
      merge_discussion(pool, scope, alice, closed, discussion.id).resolved,
    )
  })
}

///|
async test "discussions reject cross MR access invalid bodies and bound pagination" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@test_support.merge_test_commit(dir, "one", base, "one\n"))
    ignore(@test_support.merge_test_commit(dir, "two", base, "two\n"))
    let one = create_merge_request(
      pool, scope, dir, alice, "One", "", "one", "master", false,
    )
    let two = create_merge_request(
      pool, scope, dir, alice, "Two", "", "two", "master", false,
    )
    submit_merge_comment(pool, alice, one, "Start")
    let id = list_merge_discussions(pool, scope, alice, one, 1L)[0].id
    try
      ignore(reply_merge_discussion(pool, scope, bob, one, id, "Denied"))
    catch {
      @domain.NotFound(_) | @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non contributor reply accepted")
    }
    for body in ["", "   ", "x".repeat(20001)] {
      try
        ignore(reply_merge_discussion(pool, scope, alice, one, id, body))
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("invalid reply accepted")
      }
    }
    try
      ignore(reply_merge_discussion(pool, scope, alice, two, id, "Cross MR"))
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("cross MR reply accepted")
    }
    try
      set_merge_discussion_resolved(
        pool,
        scope,
        alice,
        two,
        id,
        Resolve(@ids.DiscussionStateVersion::new(1L)),
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("cross MR resolve accepted")
    }
    for i in 0..<55 {
      ignore(reply_merge_discussion(pool, scope, alice, one, id, "Reply \{i}"))
    }
    let overview = list_merge_discussions(pool, scope, alice, one, 1L)[0]
    assert_eq(overview.replies.length(), 3)
    assert_eq(overview.replies[0].body, "Reply 52")
    let first = merge_discussion(pool, scope, alice, one, id)
    let second = merge_discussion(pool, scope, alice, one, id, page=2L)
    assert_eq(first.replies.length(), 50)
    assert_eq(first.replies[0].body, "Reply 0")
    assert_eq(second.replies.length(), 5)
    assert_eq(second.replies[0].body, "Reply 50")
    assert_eq(second.replies[4].body, "Reply 54")
    for i in 0..<51 {
      submit_merge_comment(pool, alice, one, "Thread \{i}")
    }
    assert_eq(list_merge_discussions(pool, scope, alice, one, 1L).length(), 51)
    assert_eq(list_merge_discussions(pool, scope, alice, one, 2L).length(), 2)
    try
      ignore(list_merge_discussions(pool, scope, alice, one, 1L, filter="bad"))
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("invalid filter accepted")
    }
  })
}

///|
async test "discussion notifications preserve exact targets across paging and deletion" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "targets",
        @gitops.branch_sha(dir, "master"),
        "targets\n",
      ),
    )
    let mr = create_merge_request(
      pool, scope, dir, alice, "Targets", "", "targets", "master", false,
    )
    submit_merge_comment(pool, admin, mr, "Original root")
    let id = list_merge_discussions(pool, scope, alice, mr, 1L)[0].id
    let root_event = inbox_items(pool, alice, "all", 1L)[0]
    assert_eq(root_event.discussion_id, Some(id))
    assert_eq(root_event.comment_id, Some(id))
    for _ in 0..<51 {
      submit_merge_comment(pool, alice, mr, "Newer root")
    }
    for i in 0..<51 {
      ignore(reply_merge_discussion(pool, scope, admin, mr, id, "Reply \{i}"))
    }
    let event = inbox_items(pool, alice, "all", 1L)[0]
    let comment = event.comment_id.unwrap()
    assert_eq(event.discussion_id, Some(id))
    assert_true(
      event
      .url()
      .contains(
        "discussion=" + id.to_string() + "&comment=" + comment.to_string(),
      ),
    )
    assert_true(event.url().has_suffix("#comment-" + comment.to_string()))
    assert_eq(
      merge_discussion_comment_page(pool, scope, alice, mr, id, comment),
      2L,
    )
    set_merge_comment_deleted(pool, scope, admin, mr, comment, 1L, true)
    assert_eq(
      merge_discussion_comment_page(pool, scope, alice, mr, id, comment),
      2L,
    )
    set_merge_comment_deleted(pool, scope, admin, mr, comment, 1L, false)
    set_merge_discussion_resolved(
      pool,
      scope,
      admin,
      mr,
      id,
      Resolve(@ids.DiscussionStateVersion::new(1L)),
    )
    let state = inbox_items(pool, alice, "all", 1L)[0]
    assert_eq(state.kind, "discussion_resolved")
    assert_eq(state.discussion_id, Some(id))
    assert_eq(state.comment_id, None)
    assert_true(
      state
      .url()
      .has_suffix(
        "?discussion=" + id.to_string() + "#discussion-" + id.to_string(),
      ),
    )
    let group = inbox_groups(pool, alice, "all", 1L)[0]
    assert_eq(group.url(), "/alice/demo/merge-requests/1")
    assert_true(group.events[0].url().contains("discussion="))
    let newer = list_merge_discussions(pool, scope, alice, mr, 1L)[0].id
    try
      ignore(
        merge_discussion_comment_page(pool, scope, alice, mr, newer, comment),
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("cross discussion comment target accepted")
    }
  })
}

///|
async test "inline positions follow only unique ranges and preserve reopened originals" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")
    let content = "intro\nunique line\nend of range\nunchanged appendix\n"
    let head = @test_support.merge_test_commit(dir, "topic", base, content)
    let mr = create_merge_request(
      pool, scope, dir, actor, "Positions", "", "topic", "master", false,
    )
    let prepared = prepare_anchored_merge_discussion(
      pool,
      scope,
      actor,
      mr,
      dir,
      Activity(mr.range_activity_id),
      None,
      "README.md",
      "new",
      2L,
      3L,
      "keep this",
    )
    let id = create_prepared_merge_discussion(pool, scope, actor, mr, prepared)
    set_merge_discussion_resolved(
      pool,
      scope,
      actor,
      mr,
      id,
      Resolve(@ids.DiscussionStateVersion::new(1L)),
    )
    let mut current = mr
    let mut parent = head
    // Always map from the original selection, even after it temporarily disappears.
    for
      (path, text, expected) in [
        ("README.md", "inserted\n" + content, Some(3L)),
        ("guide.md", content, Some(2L)),
        ("guide.md", content + "unique line\nend of range\n", None),
        ("guide.md", "intro\nunchanged appendix\n", None),
        ("", "", None),
        (
          "guide.md",
          "unique line\nend of range\nunchanged appendix\n",
          Some(1L),
        ),
      ] {
      let entry = if path.is_empty() {
        ""
      } else {
        let blob = @gitops.merge_git(
            dir,
            ["hash-object", "-w", "--stdin"],
            input=text,
          )
          .trim()
          .to_owned()
        "100644 blob \{blob}\t\{path}\n"
      }
      let tree = @gitops.merge_git(dir, ["mktree"], input=entry)
        .trim()
        .to_owned()
      let next = @gitops.merge_git(dir, [
          "commit-tree", tree, "-p", parent, "-m", "modify",
        ])
        .trim()
        .to_owned()
      ignore(
        @gitops.merge_git(dir, ["update-ref", "refs/heads/topic", next, parent]),
      )
      current = refresh_merge_request(pool, scope, dir, current)
      let pending = merge_discussion(pool, scope, actor, current, id)
      assert_true(pending.remapping)
      assert_true(pending.display_anchor is None)
      assert_true(remap_next_discussion(pool, root))
      let thread = merge_discussion(pool, scope, actor, current, id)
      assert_true(thread.resolved)
      assert_eq(thread.state_version.0, 2L)
      assert_eq(thread.root.body, "keep this")
      let original = thread.anchor.unwrap()
      assert_eq(original.new_path, "README.md")
      assert_eq(original.head_sha, head)
      assert_eq(original.context, "2: unique line\n3: end of range\n")
      assert_eq(
        thread.display_anchor.map(anchor => anchor.start_line),
        expected,
      )
      if expected is Some(line) {
        let anchor = thread.display_anchor.unwrap()
        assert_eq(anchor.head_sha, next)
        assert_eq(anchor.new_path, path)
        assert_eq(anchor.end_line, line + 1L)
      }
      parent = next
    }
    set_merge_discussion_resolved(
      pool,
      scope,
      actor,
      current,
      id,
      Reopen(@ids.DiscussionStateVersion::new(2L)),
    )
    let reopened = merge_discussion(pool, scope, actor, current, id)
    assert_false(reopened.resolved)
    assert_eq(reopened.state_version.0, 3L)
    assert_eq(reopened.anchor.unwrap().head_sha, head)
    assert_eq(reopened.display_anchor.unwrap().head_sha, parent)
  })
}

///|
async test "reopen, mark ready and retarget remap a resolved discussion" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")
    let content = "intro\nunique line\nend of range\nunchanged appendix\n"
    let head = @test_support.merge_test_commit(dir, "topic", base, content)
    let mr = create_merge_request(
      pool, scope, dir, actor, "Positions", "", "topic", "master", false,
    )
    let prepared = prepare_anchored_merge_discussion(
      pool,
      scope,
      actor,
      mr,
      dir,
      Activity(mr.range_activity_id),
      None,
      "README.md",
      "new",
      2L,
      3L,
      "keep this",
    )
    let id = create_prepared_merge_discussion(pool, scope, actor, mr, prepared)
    set_merge_discussion_resolved(
      pool,
      scope,
      actor,
      mr,
      id,
      Resolve(@ids.DiscussionStateVersion::new(1L)),
    )
    edit_merge_request(pool, scope, actor, mr, Close(dir))
    let closed = require_merge_request(pool, scope, mr.number)
    let next = @test_support.merge_test_commit(
      dir,
      "topic",
      head,
      "inserted\n" + content,
    )
    let reopened = activate_merge_request(
      pool,
      scope,
      dir,
      actor,
      closed,
      closed.edit_version,
      Reopen,
    )
    assert_eq(reopened.head_sha, Some(next))
    assert_true(remap_next_discussion(pool, root))
    let discussion = merge_discussion(pool, scope, actor, reopened, id)
    assert_true(discussion.resolved)
    assert_eq(discussion.anchor.unwrap().start_line, 2L)
    edit_merge_request(pool, scope, actor, reopened, Draft(dir))
    let draft = require_merge_request(pool, scope, mr.number)
    let advanced = @test_support.merge_test_commit(
      dir,
      "topic",
      next,
      "more\ninserted\n" + content,
    )
    let ready = activate_merge_request(
      pool,
      scope,
      dir,
      actor,
      draft,
      draft.edit_version,
      MarkReady,
    )
    assert_true(remap_next_discussion(pool, root))
    assert_eq(
      merge_discussion(pool, scope, actor, ready, id).display_anchor.unwrap().start_line,
      4L,
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", base]))
    ignore(
      @test_support.merge_test_commit(
        dir,
        "topic",
        advanced,
        "again\nmore\ninserted\n" + content,
      ),
    )
    update_merge_request(
      pool,
      scope,
      dir,
      actor,
      ready,
      "Positions",
      "",
      "release",
      ready.edit_version,
    )
    let retargeted = require_merge_request(pool, scope, mr.number)
    assert_true(remap_next_discussion(pool, root))
    let moved = merge_discussion(pool, scope, actor, retargeted, id)
    assert_true(moved.resolved)
    assert_eq(moved.anchor.unwrap().start_line, 2L)
    assert_eq(moved.display_anchor.unwrap().start_line, 5L)
    assert_eq(discussion.display_anchor.map(a => a.start_line), Some(3L))
  })
}

///|
async test "remap leases fence ABA, concurrent historical comments, interruption and transaction rollback" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "unique\n")
    let mr = create_merge_request(
      pool, scope, dir, actor, "Lease", "", "topic", "master", false,
    )
    let prepared = prepare_anchored_merge_discussion(
      pool,
      scope,
      actor,
      mr,
      dir,
      Activity(mr.range_activity_id),
      None,
      "README.md",
      "new",
      1L,
      1L,
      "historical",
    )
    let id = create_prepared_merge_discussion(pool, scope, actor, mr, prepared)
    let moved = @test_support.merge_test_commit(
      dir, "topic", head, "first\nunique\n",
    )
    let next = refresh_merge_request(pool, scope, dir, mr)
    let stale = @store.claim_remap(pool).unwrap()
    assert_true(@store.claim_remap(pool) is None)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/topic", head]))
    let returned = refresh_merge_request(pool, scope, dir, next)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/topic", moved]))
    let current = refresh_merge_request(pool, scope, dir, returned)
    let interrupted = @store.claim_remap(pool).unwrap()
    assert_true(
      stale.token != interrupted.token && stale.head == interrupted.head,
    )
    assert_false(
      pool.with_transaction(tx => @store.publish_remap(tx, stale, [])),
    )
    assert_eq(@db_test.expire_remap(pool, mr.id), 1)
    let reclaimed = @store.claim_remap(pool).unwrap()
    assert_true(reclaimed.token != interrupted.token)
    assert_false(
      pool.with_transaction(tx => @store.publish_remap(tx, interrupted, [])),
    )
    let later = create_prepared_merge_discussion(
      pool, scope, actor, current, prepared,
    )
    assert_false(
      pool.with_transaction(tx => @store.publish_remap(tx, reclaimed, [])),
    )
    let job = @store.claim_remap(pool).unwrap()
    let offsets = @gitops.remap_anchors(
      dir,
      base,
      moved,
      @store.original_anchors(pool, mr.id),
    )
    assert_eq(offsets.length(), 2)
    pool.with_transaction(tx => {
      assert_true(@store.publish_remap(tx, job, offsets))
      raise @domain.BadRequest(message="fixture rollback")
    }) catch {
      @domain.BadRequest(message="fixture rollback") => ()
      err => raise err
    }
    assert_true(
      merge_discussion(pool, scope, actor, current, id).display_anchor is None,
    )
    @store.defer_remap(pool, job, failed=false)
    assert_eq(@db_test.expire_remap(pool, mr.id), 1)
    let deferred = @store.claim_remap(pool).unwrap()
    assert_eq(deferred.failures, 0)
    @store.defer_remap(pool, deferred, failed=true)
    assert_eq(@db_test.expire_remap(pool, mr.id), 1)
    let writer = @repository.repository_write_lock(root, repo)
    defer writer.close()
    assert_true(remap_next_discussion(pool, root))
    assert_false(remap_next_discussion(pool, root))
    for target in [id, later] {
      let thread = merge_discussion(pool, scope, actor, current, target)
      assert_false(thread.remapping)
      assert_eq(thread.anchor.unwrap().head_sha, head)
      assert_eq(thread.display_anchor.unwrap().start_line, 2L)
    }
  })
}

///|
async test "comparison publication proceeds while another repository remaps a full batch" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let other : @domain.RepoId = { owner: "alice", name: "parallel", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let second = other.git_dir(root)
    ignore(
      @gitops.merge_git(dir, ["clone", "--bare", "--no-hardlinks", dir, second]),
    )
    @repository.create_managed_repository(pool, root, other, "private", true)
    let sibling = @repository.repository_scope(pool, actor, other)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "unique\n")
    let mr = create_merge_request(
      pool, scope, dir, actor, "First", "", "topic", "master", false,
    )
    let anchor = @gitops.validate_diff_anchor(
      dir,
      current_comparison(mr),
      None,
      "README.md",
      "new",
      1L,
      1L,
    )
    pool.with_transaction(tx => {
      for i in 0..<100 {
        let id = @store.insert_root(
          tx,
          mr.id,
          actor.id,
          "comment \{i}",
          mr.range_activity_id,
        )
        ignore(@store.anchor(tx, anchor, id, mr.id))
      }
    })
    let other_head = @test_support.merge_test_commit(
      second, "feature", base, "other\n",
    )
    let other_mr = create_merge_request(
      pool, sibling, second, actor, "Second", "", "feature", "master", false,
    )
    let next = @test_support.merge_test_commit(
      dir, "topic", head, "prefix\nunique\n",
    )
    record_comparison_test_push(pool, scope, actor, "topic", head, next)
    assert_true(
      refresh_repository_comparisons(pool, root, scope, (_, _) => ())
      is Processed,
    )
    assert_eq(
      require_merge_request(pool, scope, mr.number).head_sha,
      Some(next),
    )
    let tip = @test_support.merge_test_commit(
      second, "feature", other_head, "advance\n",
    )
    record_comparison_test_push(
      pool, sibling, actor, "feature", other_head, tip,
    )
    let started = @async.Semaphore(1, initial_value=0)
    let release = @async.Semaphore(1, initial_value=0)
    @async.with_task_group(group => {
      let task = group.spawn(() => {
        remap_next_discussion(pool, root, compute=(dir, base, head, batch) => {
          assert_eq(batch.length(), 100)
          started.release()
          release.acquire()
          @gitops.remap_anchors(dir, base, head, batch)
        })
      })
      @async.with_timeout(10000, () => started.acquire())
      guard @repository.try_repository_write_lock(root, repo) is Some(writer) else {
        fail("remap held writer")
      }
      defer writer.close()
      assert_true(
        refresh_repository_comparisons(pool, root, sibling, (_, _) => ())
        is Processed,
      )
      assert_eq(
        require_merge_request(pool, sibling, other_mr.number).head_sha,
        Some(tip),
      )
      release.release()
      assert_true(task.wait())
    })
    assert_false(remap_next_discussion(pool, root))
  })
}
