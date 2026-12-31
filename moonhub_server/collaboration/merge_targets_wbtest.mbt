///|
async test "retargeting identical commits versions reviews and merges only the new target" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", base]))
    let source = @test_support.merge_test_commit(
      dir, "feature", base, "feature\n",
    )
    let mr = create_merge_request(
      pool, scope, dir, actor, "Original", "Body", "feature", "master", false,
    )
    save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "release",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    request_merge_review(pool, actor, scope, mr, reviewer.id)
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr.number,
      observed_range(mr),
      Approve("Approved old target"),
    )
    let prepared = prepare_anchored_merge_discussion(
      pool,
      scope,
      reviewer,
      mr,
      dir,
      Activity(1L),
      None,
      "README.md",
      "new",
      1L,
      1L,
      "Keep the original anchor",
    )
    let discussion = create_prepared_merge_discussion(
      pool, scope, reviewer, mr, prepared,
    )
    update_merge_request(
      pool,
      scope,
      dir,
      actor,
      mr,
      "Retargeted",
      "New body",
      "release",
      @ids.MergeEditVersion::new(1L),
    )
    let current = require_merge_request(pool, scope, mr.number)
    assert_eq(current.target, "release")
    assert_eq(current.title, "Retargeted")
    assert_eq(current.description, "New body")
    assert_true(current.range_activity_id != mr.range_activity_id)
    assert_eq(current.edit_version.0, 2L)
    assert_eq(current_comparison(current).target_branch, "release")
    assert_eq(
      comparison_for_activity(pool, current, version=1L).target_branch,
      "master",
    )
    assert_eq(current_comparison(current).target_sha, base)
    assert_eq(merge_review_counts(pool, scope, current).0, 0L)
    assert_eq(merge_review_counts(pool, scope, mr).0, 0L)
    let requests = review_requests(pool, actor, scope, current)
    assert_eq(requests[0].request_round.0, 1L)
    assert_true(requests[0].pending)
    let saved = merge_discussion(pool, scope, actor, current, discussion)
    assert_eq(saved.version, 1L)
    assert_true(saved.anchor is Some({ head_sha, .. }) && head_sha == source)
    {
      let event = @db_test.merge_activity_rows(pool, mr.id)
      assert_eq((event.actor_id : Int64), actor.id.0)
      assert_eq((event.version : Int64), current.range_activity_id)
      assert_eq(
        (event.body : String),
        "Changed target branch from `master` to `release`.",
      )
      assert_true(@db_test.review_event_count(pool))
    }
    update_merge_request(
      pool,
      scope,
      dir,
      actor,
      current,
      current.title,
      current.description,
      "release",
      @ids.MergeEditVersion::new(2L),
    )
    assert_eq(require_merge_request(pool, scope, mr.number).edit_version.0, 2L)
    try
      update_merge_request(
        pool,
        scope,
        dir,
        actor,
        mr,
        "Stale",
        "",
        "master",
        @ids.MergeEditVersion::new(1L),
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale edit accepted")
    }
    try
      enqueue_merge(pool, scope, dir, actor, mr.number, observed_merge(mr))
    catch {
      ObservationConflict(..) => ()
      err => raise err
    } noraise {
      _ => fail("old revision accepted")
    }
    try
      enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        current.number,
        observed_merge(current),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("old approval counted for new target")
    }
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      current.number,
      observed_range(current),
      Approve("Approved new target"),
    )
    enqueue_merge(
      pool,
      scope,
      dir,
      actor,
      current.number,
      observed_merge(current),
    )
    try
      update_merge_request(
        pool,
        scope,
        dir,
        actor,
        current,
        "Busy",
        "",
        "master",
        @ids.MergeEditVersion::new(2L),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("queued merge was retargeted")
    }
    assert_true(run_next_merge_job(pool, root))
    let merged = require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged")
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    assert_eq(@gitops.branch_sha(dir, "release"), merged.merged_sha)
    try
      update_merge_request(
        pool,
        scope,
        dir,
        actor,
        merged,
        "Merged",
        "",
        "master",
        @ids.MergeEditVersion::new(2L),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("merged MR was retargeted")
    }
  })
}

///|
async test "retarget failures preserve metadata and draft and conflict comparisons remain editable" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", base]))
    let source = @test_support.merge_test_commit(
      dir, "feature", base, "source\n",
    )
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/included", source]),
    )
    let mr = create_merge_request(
      pool, scope, dir, actor, "Original", "Body", "feature", "master", true,
    )
    let duplicate = create_merge_request(
      pool, scope, dir, actor, "Duplicate", "", "feature", "release", false,
    )
    for target in ["feature", "missing", "--bad", "included", "release"] {
      try
        update_merge_request(
          pool,
          scope,
          dir,
          actor,
          mr,
          "Must roll back",
          "Changed",
          target,
          @ids.MergeEditVersion::new(1L),
        )
      catch {
        @domain.BadRequest(_) | @gitops.Failure(_) => ()
        err => raise err
      } noraise {
        _ => fail("invalid target accepted: " + target)
      }
      let current = require_merge_request(pool, scope, mr.number)
      assert_eq(current.target, "master")
      assert_eq(current.title, "Original")
      assert_eq(current.description, "Body")
      assert_eq(current.range_activity_id, 1L)
      assert_eq(current.edit_version.0, 1L)
    }
    ignore(@db_test.grant_team_membership(pool, scope.team_id, bob.id))
    try
      update_merge_request(
        pool,
        scope,
        dir,
        bob,
        mr,
        "Denied",
        "",
        "release",
        @ids.MergeEditVersion::new(1L),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non-author member retargeted MR")
    }
    edit_merge_request(pool, scope, actor, duplicate, Close(dir))
    update_merge_request(
      pool,
      scope,
      dir,
      actor,
      mr,
      mr.title,
      mr.description,
      "release",
      @ids.MergeEditVersion::new(1L),
    )
    let draft = require_merge_request(pool, scope, mr.number)
    assert_true(draft.draft)
    assert_true(draft.range_activity_id != mr.range_activity_id)
    assert_true(merge_checks(pool, draft).is_empty())
    ignore(
      @test_support.merge_test_commit(
        dir, "conflict", base, "conflicting target\n",
      ),
    )
    update_merge_request(
      pool,
      scope,
      dir,
      actor,
      draft,
      draft.title,
      draft.description,
      "conflict",
      @ids.MergeEditVersion::new(2L),
    )
    let conflicted = require_merge_request(pool, scope, mr.number)
    assert_eq(conflicted.target, "conflict")
    assert_false(current_comparison(conflicted).block_reason.is_empty())
    assert_eq(current_comparison(conflicted).merge_tree, "")
    edit_merge_request(pool, scope, actor, conflicted, Close(dir))
    let closed = require_merge_request(pool, scope, mr.number)
    try
      update_merge_request(
        pool,
        scope,
        dir,
        actor,
        closed,
        "Closed",
        "",
        "master",
        closed.edit_version,
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("closed MR was retargeted")
    }
    assert_eq(require_merge_request(pool, scope, mr.number).target, "conflict")
  })
}

///|
async test "same SHA target round trip fences the original review and execution grant" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let author = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, author, repo)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", base]))
    ignore(@test_support.merge_test_commit(dir, "feature", base, "topic"))
    save_branch_rule(
      pool,
      scope,
      dir,
      author,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    let original = create_merge_request(
      pool, scope, dir, author, "Same tips", "", "feature", "master", false,
    )
    approve_merge_checks(pool, scope, dir, author, original)
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      original.number,
      observed_range(original),
      Approve(""),
    )
    let mut current = original
    for target in ["release", "master"] {
      update_merge_request(
        pool,
        scope,
        dir,
        author,
        current,
        current.title,
        "",
        target,
        current.edit_version,
      )
      let changed = require_merge_request(pool, scope, original.number)
      assert_eq(changed.head_sha, original.head_sha)
      assert_eq(changed.target_sha, Some(base))
      assert_true(changed.check_generation > current.check_generation)
      assert_eq(merge_review_counts(pool, scope, changed), (0L, 0L))
      assert_eq(
        merge_list_metadata(pool, scope, [changed])[changed.id].approvals,
        0L,
      )
      assert_eq(
        comparison_for_activity(
          pool,
          changed,
          version=current.range_activity_id,
        ).target_branch,
        current.target,
      )
      assert_eq(
        required_merge_approvals(pool, scope, changed.target),
        if target == "master" {
          1L
        } else {
          0L
        },
      )
      current = changed
    }
    try
      submit_merge_review(
        pool,
        scope,
        dir,
        reviewer,
        original.number,
        observed_range(original),
        Approve(""),
      )
    catch {
      ObservationConflict(..) => ()
      err => raise err
    } noraise {
      _ => fail("accepted pre-retarget approval")
    }
    try approve_merge_checks(pool, scope, dir, author, original) catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted pre-retarget execution approval")
    }
    assert_true(
      merge_readiness(pool, scope, current, Some(current_comparison(current)))
      is Blocked(code="review_required", ..),
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      current.number,
      observed_range(current),
      RequestChanges("block"),
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      current.number,
      observed_range(current),
      Approve("fixed"),
    )
    submit_merge_comment(pool, reviewer, current, "follow-up")
    assert_eq(merge_review_counts(pool, scope, current), (1L, 0L))
    assert_true(
      merge_readiness(pool, scope, current, Some(current_comparison(current)))
      is Ready,
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      current.number,
      observed_range(current),
      Withdraw("withdraw"),
    )
    assert_eq(merge_review_counts(pool, scope, current), (0L, 0L))
    assert_eq(
      merge_list_metadata(pool, scope, [current])[current.id].approvals,
      0L,
    )
    assert_true(
      merge_readiness(pool, scope, current, Some(current_comparison(current)))
      is Blocked(code="review_required", ..),
    )
    try
      enqueue_merge(
        pool,
        scope,
        dir,
        author,
        current.number,
        observed_merge(current),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("queued after the only approval was withdrawn")
    }
    assert_eq(list_merge_activity(pool, current, 1L).map(a => a.kind), [
      "withdrawn", "comment", "approved", "changes_requested", "retargeted", "retargeted",
      "approved", "checks_approved", "opened",
    ])
  })
}
