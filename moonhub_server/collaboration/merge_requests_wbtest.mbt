///|
fn observed_range(mr : MergeRequest) -> ObservedReviewRange {
  {
    head_sha: mr.head_sha.unwrap(),
    target: mr.target,
    merge_base_sha: mr.merge_base_sha.unwrap(),
    check_generation: mr.check_generation,
  }
}

///|
fn observed_merge(mr : MergeRequest) -> ObservedMerge {
  { range: observed_range(mr), edit_version: mr.edit_version, }
}

///|
async test "merge requests require version-bound approval and publish a two-parent merge" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    @repository.set_pipeline_push_enabled(pool, root, alice, repo, true)
    let original = @gitops.branch_sha(git_dir, "master")
    let source = @test_support.merge_test_commit(
      git_dir, "feature/one", original, "feature\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "First MR", "Description", "feature/one", "master",
      false,
    )
    assert_eq(mr.number, 1L)
    assert_eq(mr.range_activity_id, 1L)
    assert_eq(current_comparison(mr).source_sha, source)
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    try
      enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    catch {
      @domain.BadRequest(_) | @gitops.Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("merged without required approval")
    }
    try
      submit_merge_review(
        pool,
        scope,
        git_dir,
        alice,
        mr.number,
        observed_range(mr),
        Approve(""),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("author approved their own MR")
    }
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      Approve("Reviewed"),
    )
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    try
      enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    catch {
      @domain.BadRequest(_) | @gitops.Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("queued the same merge twice")
    }
    assert_true(run_next_merge_job(pool, root))
    let merged = require_merge_request(pool, scope, 1L)
    assert_eq(merged.status, "merged", msg=merged.job_error)
    assert_eq(merged.job_status, "succeeded")
    let events = @db_test.ref_events(pool, scope.id)
    assert_eq(events.length(), 1)
    assert_eq(events[0].state, "ready")
    assert_eq(events[0].reference, "refs/heads/master")
    assert_eq(events[0].commit_sha, merged.merged_sha)
    assert_eq(@gitops.branch_sha(git_dir, "master"), merged.merged_sha)
    assert_eq(
      @gitops.merge_git(git_dir, [
        "show",
        "-s",
        "--format=%P|%an|%ae|%cn|%ce",
        merged.merged_sha,
      ])
      .trim()
      .to_owned(),
      "\{original} \{source}|alice|\{alice.id.0}+alice@users.noreply.moonhub.invalid|alice|\{alice.id.0}+alice@users.noreply.moonhub.invalid",
    )
    assert_eq(@gitops.branch_sha(git_dir, "feature/one"), source)
    assert_true(!run_next_merge_job(pool, root))
  })
}

///|
async test "self approval is branch scoped, opt in, and counts only while enabled" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(
      @test_support.merge_test_commit(git_dir, "feature", base, "source\n"),
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Self approval", "", "feature", "master", false,
    )
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    assert_false(merge_self_approval_allowed(pool, mr))
    try
      submit_merge_review(
        pool,
        scope,
        git_dir,
        alice,
        mr.number,
        observed_range(mr),
        Approve(""),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("author approval worked before the rule was enabled")
    }

    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: true,
        merge_queue: Clear,
      }),
    )
    assert_true(merge_self_approval_allowed(pool, mr))
    for branch in ["release", "unprotected"] {
      ignore(
        @gitops.merge_git(git_dir, ["update-ref", "refs/heads/" + branch, base]),
      )
      if branch == "release" {
        save_branch_rule(
          pool,
          scope,
          git_dir,
          alice,
          branch,
          Protect({
            approvals: 1L,
            checks: [],
            allow_self_approval: false,
            merge_queue: Clear,
          }),
        )
      }
      let other = create_merge_request(
        pool, scope, git_dir, alice, "Other target", "", "feature", branch, false,
      )
      assert_false(merge_self_approval_allowed(pool, other))
      try
        submit_merge_review(
          pool,
          scope,
          git_dir,
          alice,
          other.number,
          observed_range(other),
          Approve(""),
        )
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("a different target inherited self approval")
      }
    }
    try
      submit_merge_review(
        pool,
        scope,
        git_dir,
        alice,
        mr.number,
        observed_range(mr),
        MergeReview::RequestChanges(""),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("author submitted a changes_requested review decision")
    }
    submit_merge_review(
      pool,
      scope,
      git_dir,
      alice,
      mr.number,
      observed_range(mr),
      Approve(""),
    )
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)
    assert_eq(merge_list_metadata(pool, scope, [mr])[mr.id].approvals, 1L)
    assert_eq(merge_blocker(pool, scope, mr, current_comparison(mr)), "")

    submit_merge_review(
      pool,
      scope,
      git_dir,
      alice,
      mr.number,
      observed_range(mr),
      Withdraw("rechecking"),
    )
    assert_eq(merge_review_counts(pool, scope, mr).0, 0L)
    assert_eq(merge_list_metadata(pool, scope, [mr])[mr.id].approvals, 0L)
    assert_true(
      merge_blocker(pool, scope, mr, current_comparison(mr)).contains(
        "approval",
      ),
    )

    submit_merge_review(
      pool,
      scope,
      git_dir,
      alice,
      mr.number,
      observed_range(mr),
      Approve(""),
    )
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)

    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    assert_eq(merge_review_counts(pool, scope, mr).0, 0L)
    assert_eq(merge_list_metadata(pool, scope, [mr])[mr.id].approvals, 0L)
    assert_true(
      merge_blocker(pool, scope, mr, current_comparison(mr)).contains(
        "another team member",
      ),
    )
    try
      enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("queued a merge using self approval after it was disabled")
    }

    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: true,
        merge_queue: Clear,
      }),
    )
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    assert_true(run_next_merge_job(pool, root))
    let failed = require_merge_request(pool, scope, mr.number)
    assert_eq(failed.status, "open")
    assert_eq(failed.job_status, "failed")
    assert_eq(@gitops.branch_sha(git_dir, "master"), base)
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: true,
        merge_queue: Clear,
      }),
    )
    enqueue_merge(
      pool,
      scope,
      git_dir,
      alice,
      failed.number,
      observed_merge(failed),
    )
    assert_true(run_next_merge_job(pool, root))
    assert_eq(require_merge_request(pool, scope, mr.number).status, "merged")
  })
}

///|
async test "push invalidates approvals and stale queued merges never overwrite branches" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    let first = @test_support.merge_test_commit(
      git_dir, "feature", base, "one\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Changing source", "", "feature", "master", false,
    )
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      Approve(""),
    )
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    let second = @test_support.merge_test_commit(
      git_dir, "feature", first, "two\n",
    )
    assert_true(run_next_merge_job(pool, root))
    let failed = require_merge_request(pool, scope, mr.number)
    assert_eq(failed.job_status, "failed")
    assert_true(
      failed.job_error.contains("branches changed"),
      msg=failed.job_error,
    )
    assert_eq(@gitops.branch_sha(git_dir, "master"), base)
    let latest = refresh_merge_request(pool, scope, git_dir, failed)
    assert_true(latest.range_activity_id != mr.range_activity_id)
    assert_eq(current_comparison(latest).source_sha, second)
    assert_eq(merge_review_counts(pool, scope, latest).0, 0L)
    assert_eq(
      comparison_for_activity(pool, latest, version=1L).source_sha,
      first,
    )
    try
      submit_merge_review(
        pool,
        scope,
        git_dir,
        admin,
        mr.number,
        observed_range(mr),
        Approve(""),
      )
    catch {
      ObservationConflict(..) => ()
      err => raise err
    } noraise {
      _ => fail("accepted review of a stale version")
    }
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      latest.number,
      observed_range(latest),
      Approve(""),
    )
    enqueue_merge(
      pool,
      scope,
      git_dir,
      alice,
      latest.number,
      observed_merge(latest),
    )
    assert_true(run_next_merge_job(pool, root))
    assert_eq(require_merge_request(pool, scope, mr.number).status, "merged")
  })
}

///|
async test "drafts conflicts and changes requested block merges" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(
      @test_support.merge_test_commit(git_dir, "feature", base, "source\n"),
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Draft", "", "feature", "master", true,
    )
    assert_true(
      merge_blocker(pool, scope, mr, current_comparison(mr)).contains("Draft"),
    )
    try
      ignore(
        activate_merge_request(
          pool,
          scope,
          git_dir,
          alice,
          mr,
          @ids.MergeEditVersion::new(mr.edit_version.0 + 1L),
          MarkReady,
        ),
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale metadata activated a draft")
    }
    assert_true(require_merge_request(pool, scope, mr.number).draft)
    ignore(
      activate_merge_request(
        pool,
        scope,
        scope.repo.git_dir(root),
        alice,
        mr,
        mr.edit_version,
        MarkReady,
      ),
    )
    let mr = require_merge_request(pool, scope, mr.number)
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      RequestChanges("Please change this"),
    )
    assert_true(
      merge_blocker(pool, scope, mr, current_comparison(mr)).contains("Changes"),
    )
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      Withdraw(""),
    )
    assert_eq(merge_blocker(pool, scope, mr, current_comparison(mr)), "")
    ignore(
      @test_support.merge_test_commit(
        git_dir, "master", base, "conflicting target\n",
      ),
    )
    let mr = refresh_merge_request(pool, scope, git_dir, mr)
    assert_eq(mr.range_activity_id, 1L)
    assert_true(current_comparison(mr).block_reason.contains("conflicts"))
    try
      enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    catch {
      @domain.BadRequest(_) | @gitops.Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("queued a conflicting merge")
    }
  })
}

///|
async test "merge execution rechecks permissions and deleted source branches" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(
      @test_support.merge_test_commit(git_dir, "feature", base, "source\n"),
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Permissions", "", "feature", "master", false,
    )
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    {
      let _ = @db_test.remove_alice_membership(pool)
    }
    assert_true(run_next_merge_job(pool, root))
    assert_eq(
      require_merge_request(pool, scope, mr.number).job_status,
      "failed",
    )
    assert_eq(@gitops.branch_sha(git_dir, "master"), base)
    {
      let _ = @db_test.restore_alice_membership(pool)
    }
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "-d", "refs/heads/feature"]),
    )
    assert_true(run_next_merge_job(pool, root))
    let failed = require_merge_request(pool, scope, mr.number)
    assert_eq(failed.job_status, "failed")
    assert_true(failed.job_error.contains("missing"), msg=failed.job_error)
    assert_eq(@gitops.branch_sha(git_dir, "master"), base)
    let revision = current_comparison(mr)
    ignore(@gitops.merge_git(git_dir, ["cat-file", "-e", revision.source_sha]))
  })
}

///|
async test "merge recovery uses its atomic receipt even after a later target push" {
  // Create the other installation first. Repository fixtures share one database slot.
  let mut foreign_admin : @domain.CurrentUser? = None
  @db_test.with_ssh_test_db(fresh=true, other => {
    foreign_admin = Some(@identity.active_user_by_name(other, "admin"))
  })
  let foreign = foreign_admin.unwrap()
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    @repository.set_pipeline_push_enabled(pool, root, alice, repo, true)
    let base = @gitops.branch_sha(git_dir, "master")
    let source = @test_support.merge_test_commit(
      git_dir, "feature", base, "source\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Recover", "", "feature", "master", false,
    )
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    let revision = current_comparison(mr)
    let local_admin = @identity.active_user_by_name(pool, "admin")
    assert_eq(local_admin.id, foreign.id)
    assert_eq(local_admin.name_key, foreign.name_key)
    let claim = account_git_identity(foreign.id, foreign.name_key)
    let result = @gitops.create_commit(
      git_dir,
      tree=revision.merge_tree,
      parents=[base, source],
      message="Merged by admin.\n\nCo-authored-by: admin <\{claim.email}>\n",
      author=claim,
      committer={
        name: "admin",
        email: "\{local_admin.id.0}+admin@users.noreply.moonhub.invalid",
      },
      failure_message="fixture",
    )
    {
      let _ = @db_test.mark_merge_running(pool, result, mr.id)
    }
    ignore(
      @gitops.merge_git(
        git_dir,
        ["update-ref", "--stdin"],
        input="start\nupdate refs/heads/master \{result} \{base}\ncreate refs/moonhub/merges/\{mr.id} \{result}\nprepare\ncommit\n",
      ),
    )
    let advanced = @test_support.merge_test_commit(
      git_dir, "master", result, "later push\n",
    )
    @db_test.set_user_status(pool, alice.id, "disabled")
    assert_true(run_next_merge_job(pool, root))
    let merged = require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged")
    assert_eq(merged.merged_sha, result)
    finish_merge(pool, mr, local_admin.id, result)
    assert_eq(
      require_merge_request(pool, scope, mr.number).merged_by.unwrap().id,
      alice.id,
    )
    let activity = list_merge_activity(pool, merged, 1L).filter(a => {
      a.kind == "merged"
    })
    assert_eq(activity.length(), 1)
    assert_true(activity[0].actor_id == Some(alice.id))
    assert_eq(activity[0].body, result)
    let events = @db_test.ref_events(pool, scope.id)
    assert_eq(events.length(), 1)
    assert_eq(events[0].commit_sha, result)
    assert_eq(@gitops.branch_sha(git_dir, "master"), advanced)
    assert_true(!run_next_merge_job(pool, root))
    let count : Int64 = @db_test.merge_activity_count(pool, mr.id)
    assert_eq(count, 1L)
  })
}

///|
async test "branch protection rejects direct updates deletes and internal refs" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let scope = @repository.repository_scope(pool, alice, repo)
    let sha = @gitops.branch_sha(git_dir, "master")
    let zero = "0".repeat(sha.length())
    let implicit_head = "\{zero} \{sha} HEAD\n"
    let branch = "\{zero} \{sha} refs/heads/master\n"
    check_received_ref_rules(
      pool,
      scope,
      implicit_head + branch,
      ref_transaction=true,
    )
    for
      (updates, transaction) in [
        (implicit_head + branch, false),
        (implicit_head, true),
        (implicit_head + "\{sha} \{sha} refs/heads/master\n", true),
        (implicit_head + "\{zero} \{sha} refs/tags/v1\n", true),
      ] {
      try
        check_received_ref_rules(
          pool,
          scope,
          updates,
          ref_transaction=transaction,
        )
      catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted an unmatched or client-supplied HEAD update")
      }
    }
    check_received_ref_rules(pool, scope, "\{sha} \{sha} refs/heads/master\n")
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    try
      check_received_ref_rules(
        pool,
        scope,
        implicit_head + branch,
        ref_transaction=true,
      )
    catch {
      @domain.Forbidden(message~) =>
        assert_true(message.contains("branch 'master' is protected"))
      err => raise err
    } noraise {
      _ => fail("implicit HEAD bypassed the protected branch")
    }
    for
      update in [
        "\{sha} \{sha} refs/heads/master\n",
        "\{sha} \{zero} refs/heads/master\n",
        "\{zero} \{sha} refs/moonhub/merges/1\n",
        "\{zero} \{sha} refs/pull/42/head\n",
        "\{sha} \{zero} refs/pull/42/merge\n",
        "\{sha} \{sha} refs/pull/42/head\n",
      ] {
      try check_received_ref_rules(pool, scope, update) catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted protected or internal ref update")
      }
    }
    try
      @repository.authorize_repository(pool, bob, repo, @repository.Write)
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("nonmember pushed to private repository")
    }
    check_received_ref_rules(
      pool,
      scope,
      "\{zero} \{sha} refs/heads/feature\n\{zero} \{sha} refs/tags/v1\n",
    )
    save_branch_rule(pool, scope, git_dir, alice, "master", Remove)
    check_received_ref_rules(pool, scope, "\{sha} \{sha} refs/heads/master\n")
  })
}

///|
async test "merge branch parser rejects ref expressions and unrelated histories" {
  @test_support.with_git_test_repo((_, git_dir) => {
    for
      branch in [
        "master~1", "master^{commit}", "-bad", "../master", "a..b", "a.lock", "",
        "master\n",
      ] {
      try @gitops.branch_sha(git_dir, branch) catch {
        @domain.BadRequest(_) | @gitops.Failure(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid branch: \{branch}")
      }
    }
    ignore(
      @gitops.merge_git(git_dir, [
        "symbolic-ref", "refs/heads/alias", "refs/heads/master",
      ]),
    )
    try @gitops.branch_sha(git_dir, "alias") catch {
      @domain.BadRequest(_) | @gitops.Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted symbolic branch")
    }
    let tree = @gitops.merge_git(git_dir, ["rev-parse", "master^{tree}"])
      .trim()
      .to_owned()
    let orphan = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-m", "unrelated",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/orphan", orphan]),
    )
    try @gitops.compare_branches(git_dir, "orphan", "master") catch {
      @domain.BadRequest(_) | @gitops.Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted unrelated histories")
    }
  })
}

///|
async test "two queued merge requests cannot overwrite the same target" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(@test_support.merge_test_commit(git_dir, "one", base, "one\n"))
    ignore(@test_support.merge_test_commit(git_dir, "two", base, "two\n"))
    let first = create_merge_request(
      pool, scope, git_dir, alice, "First", "", "one", "master", false,
    )
    let second = create_merge_request(
      pool, scope, git_dir, alice, "Second", "", "two", "master", false,
    )
    enqueue_merge(
      pool,
      scope,
      git_dir,
      alice,
      first.number,
      observed_merge(first),
    )
    enqueue_merge(
      pool,
      scope,
      git_dir,
      alice,
      second.number,
      observed_merge(second),
    )
    @async.with_task_group(group => {
      let one = group.spawn(() => run_next_merge_job(pool, root))
      let two = group.spawn(() => run_next_merge_job(pool, root))
      ignore(one.wait())
      ignore(two.wait())
    })
    ignore(run_next_merge_job(pool, root))
    let first = require_merge_request(pool, scope, first.number)
    let second = require_merge_request(pool, scope, second.number)
    assert_eq(first.status, "merged", msg=first.job_error)
    assert_eq(second.status, "open")
    assert_eq(second.job_status, "failed")
    assert_true(
      second.job_error.contains("branches changed"),
      msg=second.job_error,
    )
    assert_eq(@gitops.branch_sha(git_dir, "master"), first.merged_sha)
  })
}

///|
async test "draft and reopen cannot erase requests for changes" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "reviewed",
        @gitops.branch_sha(git_dir, "master"),
        "review\n",
      ),
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Review gate", "", "reviewed", "master", false,
    )
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      RequestChanges("Needs changes"),
    )
    edit_merge_request(pool, scope, alice, mr, Draft(git_dir))
    let current = require_merge_request(pool, scope, mr.number)
    ignore(
      activate_merge_request(
        pool,
        scope,
        scope.repo.git_dir(root),
        alice,
        current,
        current.edit_version,
        MarkReady,
      ),
    )
    edit_merge_request(
      pool,
      scope,
      alice,
      require_merge_request(pool, scope, mr.number),
      Close(git_dir),
    )
    let current = require_merge_request(pool, scope, mr.number)
    ignore(
      activate_merge_request(
        pool,
        scope,
        scope.repo.git_dir(root),
        alice,
        current,
        current.edit_version,
        Reopen,
      ),
    )
    let latest = require_merge_request(pool, scope, mr.number)
    assert_true(
      merge_blocker(pool, scope, latest, current_comparison(latest)).contains(
        "Changes",
      ),
    )
  })
}

///|
async test "mismatched merge receipts fail closed without blocking other queued work" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    let source = @test_support.merge_test_commit(
      git_dir, "mismatch", base, "source\n",
    )
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Receipt", "", "mismatch", "master", false,
    )
    enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
    {
      let _ = @db_test.mark_merge_running(pool, base, mr.id)
    }
    ignore(
      @gitops.merge_git(git_dir, [
        "update-ref",
        "refs/moonhub/merges/\{mr.id}",
        source,
      ]),
    )
    assert_true(run_next_merge_job(pool, root))
    let failed = require_merge_request(pool, scope, mr.number)
    assert_eq(failed.job_status, "failed")
    assert_true(failed.job_error.contains("operator inspection"))
    assert_eq(@gitops.branch_sha(git_dir, "master"), base)
    assert_true(!run_next_merge_job(pool, root))
  })
}

///|
async test "self approvals retain version, contributor and independent review gates" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    let first = @test_support.merge_test_commit(git_dir, "self", base, "one")
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Versioned self approval", "", "self", "master",
      false,
    )
    save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: true,
        merge_queue: Clear,
      }),
    )
    submit_merge_review(
      pool,
      scope,
      git_dir,
      alice,
      mr.number,
      observed_range(mr),
      Approve(""),
    )
    submit_merge_review(
      pool,
      scope,
      git_dir,
      admin,
      mr.number,
      observed_range(mr),
      RequestChanges("Please fix"),
    )
    assert_eq(merge_review_counts(pool, scope, mr), (1L, 1L))
    assert_eq(merge_list_metadata(pool, scope, [mr])[mr.id].approvals, 1L)
    let other = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "public",
    })
    assert_eq(merge_review_counts(pool, other, mr), (0L, 0L))
    assert_true(merge_list_metadata(pool, other, [mr]).is_empty())
    assert_true(
      merge_blocker(pool, scope, mr, current_comparison(mr)).contains(
        "Changes have been requested",
      ),
    )
    ignore(@test_support.merge_test_commit(git_dir, "self", first, "two"))
    let latest = refresh_merge_request(pool, scope, git_dir, mr)
    assert_true(latest.range_activity_id != mr.range_activity_id)
    assert_eq(merge_review_counts(pool, scope, latest), (0L, 1L))
    assert_eq(
      merge_list_metadata(pool, scope, [latest])[latest.id].approvals,
      0L,
    )
    try
      submit_merge_review(
        pool,
        scope,
        git_dir,
        alice,
        mr.number,
        observed_range(mr),
        Approve(""),
      )
    catch {
      ObservationConflict(..) => ()
      err => raise err
    } noraise {
      _ => fail("stale self approval accepted")
    }
    submit_merge_review(
      pool,
      scope,
      git_dir,
      alice,
      latest.number,
      observed_range(latest),
      Approve(""),
    )
    ignore(@db_test.remove_team_member(pool, scope.team_id, alice.id))
    assert_eq(merge_review_counts(pool, scope, latest).0, 0L)
    assert_eq(
      merge_list_metadata(pool, scope, [latest])[latest.id].approvals,
      0L,
    )
    try
      submit_merge_review(
        pool,
        scope,
        git_dir,
        alice,
        latest.number,
        observed_range(latest),
        Approve(""),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("author approved after contributor access was revoked")
    }
  })
}

///|
async test "commit PRs match current revisions and merges once within the repository" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, {
      owner: "alice",
      name: "demo",
    })
    let sha = "a".repeat(40)
    @db_test.seed_versioned_merge(pool, sha)
    let admin = @identity.active_user_by_name(pool, "admin")
    pool.with_transaction(tx => {
      ignore(@store.mark_merged(tx, sha, 3L, actor.id))
      ignore(@store.mark_merged(tx, sha, 4L, admin.id))
      ignore(@store.insert_activity(tx, 3L, actor.id.0, "merged", sha, 1L))
      ignore(@store.insert_activity(tx, 4L, admin.id.0, "merged", sha, 1L))
    })
    ignore(@db_test.disable_site_admin(pool))
    for _ in 0..<51 {
      ignore(@db_test.seed_merge_comment(pool, 4L, actor.id, "Merged by Alice"))
    }
    let by_sha = commit_pull_requests(pool, scope, [sha, "other", "missing"])
    assert_eq(by_sha[sha].map(row => row.number), [4L, 3L, 1L])
    assert_eq(by_sha[sha][0].merged_by.unwrap().id, admin.id)
    assert_eq(by_sha[sha][1].merged_by.unwrap().id, actor.id)
    assert_true(by_sha[sha][2].merged_by is None)
    assert_true(by_sha["other"].all(row => row.merged_by is None))
    assert_false(by_sha.contains("missing"))
    let merged = require_merge_request(pool, scope, 4L)
    assert_eq(merged.merged_by.unwrap().display_name, admin.display_name)
    assert_true(
      list_merge_activity(pool, merged, 1L).all(a => a.kind == "comment"),
    )
    let rows = list_merge_requests(pool, scope, "merged", 1L)
    assert_eq(rows.map(row => row.merged_by.unwrap().id), [admin.id, actor.id])
    @db_test.reset_merge_version(pool)
    assert_eq(
      commit_pull_requests(pool, scope, [sha])[sha].map(row => row.number),
      [4L, 3L, 2L, 1L],
    )
  })
}

///|
async fn wait_until(timeout_ms : Int32, check : async () -> Bool) -> Unit {
  @async.with_timeout(timeout_ms, () => {
    for ;; {
      if check() {
        break
      }
      @async.sleep(15)
    }
  })
}

///|
async test "start_merge_worker and comparison worker wake promptly on merge and lock contention" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(@test_support.merge_test_commit(git_dir, "wake", base, "wake\n"))
    ignore(@test_support.merge_test_commit(git_dir, "peer", base, "peer\n"))
    let first = create_merge_request(
      pool, scope, git_dir, alice, "Wake merge", "", "wake", "master", false,
    )
    let peer = create_merge_request(
      pool, scope, git_dir, alice, "Peer recompare", "", "peer", "master", false,
    )
    @async.with_task_group(group => {
      start_merge_worker(pool, root, group, idle_wait_ms=10_000)
      start_merge_comparison_worker(
        pool,
        root,
        group,
        request_run_cancellation=(_, _) => (),
        idle_wait_ms=10_000,
      )
      @async.sleep(30)
      enqueue_merge(
        pool,
        scope,
        git_dir,
        alice,
        first.number,
        observed_merge(first),
      )
      wait_until(5_000, () => {
        let merged = require_merge_request(pool, scope, first.number)
        merged.status == "merged" &&
        require_merge_request(pool, scope, peer.number).target_sha ==
        Some(merged.merged_sha)
      })
      // Hold the repository write lock across enqueue_merge so the worker's
      // first woken attempt sees Busy instead of Idle.
      let head = @gitops.branch_sha(git_dir, "master")
      ignore(@test_support.merge_test_commit(git_dir, "busy", head, "busy\n"))
      let busy = create_merge_request(
        pool, scope, git_dir, alice, "Busy retry", "", "busy", "master", false,
      )
      {
        let lock = @repository.repository_write_lock(root, repo)
        defer lock.close()
        enqueue_merge(
          pool,
          scope,
          git_dir,
          alice,
          busy.number,
          observed_merge(busy),
        )
        @async.sleep(50)
      }
      wait_until(5_000, () => {
        require_merge_request(pool, scope, busy.number).status == "merged"
      })
    })
  })
}

///|
async test "start_merge_worker wakes immediately when enqueue_merge commits" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(@test_support.merge_test_commit(git_dir, "wake", base, "wake\n"))
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Wake merge worker", "", "wake", "master", false,
    )
    @async.with_task_group(group => {
      start_merge_worker(pool, root, group, idle_wait_ms=10_000)
      @async.sleep(30)
      enqueue_merge(pool, scope, git_dir, alice, mr.number, observed_merge(mr))
      @async.with_timeout(5_000, () => {
        for ;; {
          if require_merge_request(pool, scope, mr.number).status == "merged" {
            break
          }
          @async.sleep(15)
        }
      })
    })
  })
}

///|
async test "approval follows the reviewed range and never revives after a force push" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "feature", base, "change")
    let mr = create_merge_request(
      pool, scope, dir, actor, "Range", "", "feature", "master", false,
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr.number,
      observed_range(mr),
      Approve("reviewed"),
    )
    submit_merge_comment(pool, reviewer, mr, "follow-up")
    let executor = @gitops.DiffExecutor::new()
    let manifest = executor.manifest(dir, base, head)
    let file = manifest.files
      .iter()
      .find_first(f => f.new_path == "README.md")
      .unwrap()
    set_merge_file_viewed(pool, scope, reviewer, mr, file, true)
    let patch = @gitops.merge_git(dir, ["diff", base, head])
    assert_false(patch.is_empty())
    let tree = @gitops.merge_git(dir, ["rev-parse", "master^{tree}"])
      .trim()
      .to_owned()
    let refs = @gitops.merge_git(dir, [
      "for-each-ref", "--format=%(refname)", "refs/moonhub/", "refs/pull/",
    ])
    let mut parent = base
    let mut newer = mr
    for i in 0..<100 {
      let next = @gitops.create_commit(
        dir,
        tree~,
        parents=[parent],
        message="base only \{i}",
        author=@gitops.system_git_identity,
        committer=@gitops.system_git_identity,
        failure_message="failed to advance base",
      )
      ignore(
        @gitops.merge_git(dir, ["update-ref", "refs/heads/master", next, parent]),
      )
      newer = refresh_merge_request(pool, scope, dir, newer)
      assert_eq(newer.target_sha, Some(next))
      assert_eq(newer.range_activity_id, mr.range_activity_id)
      assert_eq(newer.merge_base_sha, Some(base))
      let revision = current_comparison(newer)
      assert_eq(
        @gitops.merge_git(dir, ["diff", revision.base_sha, revision.source_sha]),
        patch,
      )
      let progress = merge_file_progress(
        pool,
        scope,
        reviewer,
        newer,
        executor.manifest(dir, revision.base_sha, revision.source_sha),
      )
      assert_true(progress[file.id].viewed)
      assert_eq(merge_review_counts(pool, scope, newer), (1L, 0L))
      parent = next
    }
    assert_eq(
      @gitops.merge_git(dir, [
        "for-each-ref", "--format=%(refname)", "refs/moonhub/", "refs/pull/",
      ]),
      refs,
    )
    assert_eq(merge_review_counts(pool, scope, newer), (1L, 0L))
    assert_eq(merge_list_metadata(pool, scope, [newer])[mr.id].approvals, 1L)
    let other = @test_support.merge_test_commit(
      dir, "feature", head, "changed again",
    )
    let changed = refresh_merge_request(pool, scope, dir, newer)
    assert_eq(merge_review_counts(pool, scope, changed), (0L, 0L))
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/feature", head, other]),
    )
    let restored = refresh_merge_request(pool, scope, dir, changed)
    assert_eq(merge_review_counts(pool, scope, restored), (0L, 0L))
    assert_eq(merge_list_metadata(pool, scope, [restored])[mr.id].approvals, 0L)
  })
}

///|
async test "latest push approval follows the pusher even with CI disabled, including a return to the same SHA" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let owner = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, owner, repo)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "initial")
    record_comparison_test_push(
      pool,
      scope,
      admin,
      "topic",
      "0".repeat(40),
      head,
    )
    let mr = create_merge_request(
      pool, scope, dir, owner, "Topic", "", "topic", "master", false,
    )
    let rules : BranchRuleMutation = Protect({
      approvals: 0L,
      checks: [],
      allow_self_approval: true,
      merge_queue: Clear,
    })
    save_branch_rule(
      pool,
      scope,
      dir,
      owner,
      "master",
      rules,
      require_last_push_approval=true,
      dismiss_stale_approvals=false,
    )
    assert_eq(required_merge_approvals(pool, scope, "master"), 1L)
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      mr.number,
      observed_range(mr),
      Approve(""),
    )
    assert_eq(merge_review_counts(pool, scope, mr), (0L, 0L))
    assert_eq(merge_list_metadata(pool, scope, [mr])[mr.id].approvals, 0L)
    submit_merge_review(
      pool,
      scope,
      dir,
      owner,
      mr.number,
      observed_range(mr),
      Approve(""),
    )
    assert_eq(merge_review_counts(pool, scope, mr), (1L, 0L))
    assert_eq(merge_list_metadata(pool, scope, [mr])[mr.id].approvals, 1L)
    let other = @test_support.merge_test_commit(dir, "topic", head, "next")
    record_comparison_test_push(pool, scope, owner, "topic", head, other)
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/topic", head, other]),
    )
    record_comparison_test_push(pool, scope, owner, "topic", other, head)
    let current = refresh_merge_request(
      pool,
      scope,
      dir,
      require_merge_request(pool, scope, mr.number),
    )
    assert_eq(merge_review_counts(pool, scope, current), (0L, 0L))
    submit_merge_comment(pool, admin, current, "looks good")
    assert_eq(merge_review_counts(pool, scope, current), (0L, 0L))
    assert_eq(merge_list_metadata(pool, scope, [current])[mr.id].approvals, 0L)
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      current.number,
      observed_range(current),
      Approve(""),
    )
    assert_eq(merge_review_counts(pool, scope, current), (1L, 0L))
    assert_eq(merge_list_metadata(pool, scope, [current])[mr.id].approvals, 1L)
    submit_merge_review(
      pool,
      scope,
      dir,
      admin,
      current.number,
      observed_range(current),
      Withdraw(""),
    )
    assert_eq(merge_review_counts(pool, scope, current), (0L, 0L))
    assert_eq(merge_list_metadata(pool, scope, [current])[mr.id].approvals, 0L)
  })
}

///|
async test "approval compares complete changes and respects opt out of stale dismissal" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let owner = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, owner, repo)
    let base = @gitops.branch_sha(dir, "master")
    let head = @test_support.merge_test_commit(dir, "topic", base, "same")
    let mr = create_merge_request(
      pool, scope, dir, owner, "Topic", "", "topic", "master", false,
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr.number,
      observed_range(mr),
      Approve(""),
    )
    let amended = @test_support.merge_test_commit(dir, "topic", head, "same")
    let same = refresh_merge_request(pool, scope, dir, mr)
    assert_eq(merge_review_counts(pool, scope, same), (1L, 0L))
    let rules : BranchRuleMutation = Protect({
      approvals: 1L,
      checks: [],
      allow_self_approval: false,
      merge_queue: Clear,
    })
    save_branch_rule(
      pool,
      scope,
      dir,
      owner,
      "master",
      rules,
      dismiss_stale_approvals=false,
    )
    ignore(@test_support.merge_test_commit(dir, "topic", amended, "different"))
    let changed = refresh_merge_request(pool, scope, dir, same)
    assert_eq(merge_review_counts(pool, scope, changed), (1L, 0L))
    save_branch_rule(
      pool,
      scope,
      dir,
      owner,
      "master",
      rules,
      dismiss_stale_approvals=true,
    )
    assert_eq(merge_review_counts(pool, scope, changed), (0L, 0L))
  })
}

///|
async test "coalesced source round trips permanently dismiss approvals before an equivalent amendment" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let owner = @identity.active_user_by_name(pool, "alice")
    let reviewer = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, owner, repo)
    let base = @gitops.branch_sha(dir, "master")
    let a = @test_support.merge_test_commit(dir, "topic", base, "first")
    record_comparison_test_push(pool, scope, owner, "topic", "0".repeat(40), a)
    let mr = create_merge_request(
      pool, scope, dir, owner, "Topic", "", "topic", "master", false,
    )
    save_branch_rule(
      pool,
      scope,
      dir,
      owner,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      mr.number,
      observed_range(mr),
      Approve("approved"),
    )
    assert_eq(merge_review_counts(pool, scope, mr), (1L, 0L))
    let b = @test_support.merge_test_commit(dir, "topic", a, "changed")
    record_comparison_test_push(pool, scope, owner, "topic", a, b)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/topic", a, b]))
    record_comparison_test_push(pool, scope, owner, "topic", b, a)
    let c = @test_support.merge_test_commit(dir, "topic", a, "first")
    record_comparison_test_push(pool, scope, owner, "topic", a, c)
    assert_true(
      refresh_next_merge_request(pool, root, request_run_cancellation=(_, _) => {
        ()
      }),
    )
    let amended = require_merge_request(pool, scope, mr.number)
    assert_eq(amended.head_sha, Some(c))
    assert_eq(merge_review_counts(pool, scope, amended), (0L, 0L))
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      amended.number,
      observed_range(amended),
      Approve(""),
    )
    let d = @test_support.merge_test_commit(dir, "topic", c, "first")
    let key = @identity.random_hex(16)
    for _ in 0..<2 {
      record_comparison_test_push(pool, scope, owner, "topic", c, d, key~)
    }
    let same = refresh_merge_request(
      pool,
      scope,
      dir,
      require_merge_request(pool, scope, mr.number),
    )
    assert_eq(merge_review_counts(pool, scope, same), (1L, 0L))
    for (old, new) in [(d, "0".repeat(40)), ("0".repeat(40), d)] {
      record_comparison_test_push(pool, scope, owner, "topic", old, new)
    }
    let restored = refresh_merge_request(
      pool,
      scope,
      dir,
      require_merge_request(pool, scope, mr.number),
    )
    assert_eq(merge_review_counts(pool, scope, restored), (0L, 0L))
    submit_merge_review(
      pool,
      scope,
      dir,
      reviewer,
      restored.number,
      observed_range(restored),
      Approve(""),
    )
    record_comparison_test_push(
      pool,
      scope,
      owner,
      "topic",
      d,
      a,
      confirmation="",
    )
    @repository.recover_comparison_refs_locked(pool, scope)
    assert_eq(merge_review_counts(pool, scope, restored), (0L, 0L))
  })
}

///|
async test "custom ranges exclude both starting history and target history" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let base = @gitops.branch_sha(dir, "master")
    let first = @test_support.merge_test_commit(dir, "topic", base, "first")
    let second = @test_support.merge_test_commit(dir, "topic", first, "second")
    let mr = create_merge_request(
      pool, scope, dir, actor, "Topic", "", "topic", "master", false,
    )
    let interval = merge_range(
      pool,
      dir,
      mr,
      first,
      second,
      "master",
      target_sha=base,
    )
    assert_eq(interval.base_sha, first)
    assert_eq(@gitops.revision_commit_count(dir, interval), 1L)
    assert_false(@gitops.contains_review_commit(dir, interval, first))
    try @gitops.revision_comparison(dir, interval, Some(first)) catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("excluded commit was accessible")
    }
    let empty = merge_range(pool, dir, mr, second, second, "master")
    assert_eq(@gitops.revision_commit_count(dir, empty), 0L)
    assert_true(@gitops.revision_commits(dir, empty, 1L).is_empty())
    let other = @test_support.merge_test_commit(dir, "other", base, "other")
    let fork = { ..interval, base_sha: other, target_sha: first, }
    assert_eq(@gitops.revision_commits(dir, fork, 1L).map(c => c.hash), [second])
    assert_false(@gitops.contains_review_commit(dir, fork, first))
    assert_eq(@gitops.revision_commits(dir, interval, 1L).map(c => c.hash), [
      second,
    ])
  })
}

///|
async test "interval lookup crosses a page of unrelated history and timeline reads retain priority" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    let first = @test_support.merge_test_commit(dir, "topic", base, "one")
    let inner = @test_support.merge_test_commit(dir, "topic", first, "two")
    let head = @test_support.merge_test_commit(dir, "topic", inner, "three")
    let mr = create_merge_request(
      pool, scope, dir, actor, "Deep link", "", "topic", "master", false,
    )
    let mut live = mr
    let mut parent = base
    let versions = [mr.range_activity_id]
    for i in 0..<33 {
      parent = @test_support.merge_test_commit(
        dir,
        "topic",
        parent,
        "unrelated \{i}",
      )
      live = refresh_merge_request(pool, scope, dir, live)
      versions.push(live.range_activity_id)
    }
    let found = merge_range(
      pool,
      dir,
      live,
      first,
      inner,
      "master",
      target_sha=base,
    )
    assert_eq(found.range_activity_id, mr.range_activity_id)
    assert_eq(found.source_sha, inner)
    assert_true(found.merge_tree.is_empty())
    let outside = @test_support.merge_test_commit(dir, "other", head, "outside")
    for sha in ["0".repeat(40), outside] {
      try merge_range(pool, dir, live, base, sha, "master") catch {
        @domain.NotFound(_) => ()
        err => raise err
      } noraise {
        _ => fail("selected a commit outside retained contexts")
      }
    }
    ignore(
      @test_support.merge_test_commit(dir, "master", base, "advance target"),
    )
    live = refresh_merge_request(pool, scope, dir, live)
    let timeline = timeline_comparisons(
      pool,
      live,
      versions + [mr.range_activity_id, 0L, 999999L],
    )
    assert_eq(timeline.map(r => r.range_activity_id), versions)
    assert_eq(timeline[0].source_sha, head)
    assert_eq(timeline.last().unwrap().target_sha, base)
    assert_true(live.target_sha != Some(base))
  })
}

///|
async test "mirror import frees pull numbers and isolates upstream internal refs" {
  @test_support.with_repository_test_data((pool, root) => {
    let source = "\{root}/alice/demo.git"
    let base = @gitops.branch_sha(source, "master")
    for number in [1, 2] {
      let tip = @test_support.merge_test_commit(
        source,
        "topic\{number}",
        base,
        "change\{number}\n",
      )
      ignore(@gitops.run_git(source, ["replace", tip, base]))
      ignore(
        @gitops.run_git(source, ["update-ref", "refs/pull/\{number}/head", base]),
      )
    }
    ignore(
      @gitops.run_git(source, [
        "update-ref", "refs/moonhub/current/1/target", base,
      ]),
    )
    let alice = @identity.active_user_by_name(pool, "alice")
    let team = @identity.get_team_by_name_key(pool, "alice").unwrap()
    let repo = @repository.enqueue_repository(
      pool, root, alice, team, "imported", "private", "git@source.example:group/repo.git",
    )
    assert_true(
      @repository.run_next_repository_job(
        pool,
        root,
        Some(@test_support.mock_import_config(root, source)),
      ),
    )
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    save_branch_rule(
      pool,
      scope,
      dir,
      alice,
      "master",
      Protect({
        approvals: 1L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
      dismiss_stale_approvals=true,
    )
    for number in [1L, 2L] {
      let mr = create_merge_request(
        pool,
        scope,
        dir,
        alice,
        "PR \{number}",
        "",
        "topic\{number}",
        "master",
        false,
      )
      assert_eq(mr.number, number)
      let head = mr.head_sha.unwrap()
      assert_eq(@gitops.commit_at_ref(dir, "refs/replace/\{head}"), Some(base))
      assert_true(
        @gitops.merge_git(dir, ["diff", base, head]).contains(
          "+change\{number}",
        ),
      )
      if number == 1L {
        let reviewer = @identity.active_user_by_name(pool, "admin")
        submit_merge_review(
          pool,
          scope,
          dir,
          reviewer,
          number,
          observed_range(mr),
          Approve(""),
        )
        assert_eq(merge_review_counts(pool, scope, mr), (1L, 0L))
        let next = @gitops.branch_sha(dir, "topic2")
        ignore(
          @gitops.merge_git(dir, ["update-ref", "refs/heads/topic1", next, head]),
        )
        let changed = refresh_merge_request(pool, scope, dir, mr)
        assert_eq(merge_review_counts(pool, scope, changed), (0L, 0L))
      }
      assert_eq(
        @gitops.commit_at_ref(dir, "refs/moonhub/imported/pull/\{number}/head"),
        Some(base),
      )
    }
    assert_eq(
      @gitops.commit_at_ref(
        dir, "refs/moonhub/imported/moonhub/current/1/target",
      ),
      Some(base),
    )
  })
}
