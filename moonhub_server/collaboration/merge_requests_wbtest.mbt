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
    assert_eq(mr.version, 1L)
    assert_eq(merge_revision(pool, mr).source_sha, source)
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
    try enqueue_merge(pool, scope, alice, mr, mr.version) catch {
      @domain.BadRequest(_) | @gitops.Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("merged without required approval")
    }
    try submit_merge_review(pool, alice, mr, mr.version, Approve("")) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("author approved their own MR")
    }
    submit_merge_review(pool, admin, mr, mr.version, Approve("Reviewed"))
    enqueue_merge(pool, scope, alice, mr, mr.version)
    try
      enqueue_merge(
        pool,
        scope,
        alice,
        require_merge_request(pool, scope, 1L),
        mr.version,
      )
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
    try submit_merge_review(pool, alice, mr, 1L, Approve("")) catch {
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
      try submit_merge_review(pool, alice, other, 1L, Approve("")) catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("a different target inherited self approval")
      }
    }
    for decision in [MergeReview::RequestChanges(""), MergeReview::Withdraw("")] {
      try submit_merge_review(pool, alice, mr, 1L, decision) catch {
        @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("author submitted a non-approval review decision")
      }
    }
    submit_merge_review(pool, alice, mr, 1L, Approve(""))
    assert_eq(merge_review_counts(pool, scope, mr).0, 1L)
    assert_eq(merge_list_metadata(pool, scope, [mr])[mr.id].approvals, 1L)
    assert_eq(merge_blocker(pool, scope, mr, merge_revision(pool, mr)), "")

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
      merge_blocker(pool, scope, mr, merge_revision(pool, mr)).contains(
        "another team member",
      ),
    )
    try enqueue_merge(pool, scope, alice, mr, mr.version) catch {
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
    enqueue_merge(pool, scope, alice, mr, mr.version)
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
    enqueue_merge(pool, scope, alice, failed, failed.version)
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
    submit_merge_review(pool, admin, mr, 1L, Approve(""))
    enqueue_merge(pool, scope, alice, mr, 1L)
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
    assert_eq(latest.version, 2L)
    assert_eq(merge_revision(pool, latest).source_sha, second)
    assert_eq(merge_review_counts(pool, scope, latest).0, 0L)
    assert_eq(merge_revision(pool, latest, version=1L).source_sha, first)
    try submit_merge_review(pool, admin, latest, 1L, Approve("")) catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted review of a stale version")
    }
    submit_merge_review(pool, admin, latest, 2L, Approve(""))
    enqueue_merge(pool, scope, alice, latest, 2L)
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
      merge_blocker(pool, scope, mr, merge_revision(pool, mr)).contains("Draft"),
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
      admin,
      mr,
      mr.version,
      RequestChanges("Please change this"),
    )
    assert_true(
      merge_blocker(pool, scope, mr, merge_revision(pool, mr)).contains(
        "Changes",
      ),
    )
    submit_merge_review(pool, admin, mr, mr.version, Withdraw(""))
    assert_eq(merge_blocker(pool, scope, mr, merge_revision(pool, mr)), "")
    ignore(
      @test_support.merge_test_commit(
        git_dir, "master", base, "conflicting target\n",
      ),
    )
    let mr = refresh_merge_request(pool, scope, git_dir, mr)
    assert_eq(mr.version, 2L)
    assert_true(merge_revision(pool, mr).block_reason.contains("conflicts"))
    try enqueue_merge(pool, scope, alice, mr, mr.version) catch {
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
    enqueue_merge(pool, scope, alice, mr, mr.version)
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
    enqueue_merge(
      pool,
      scope,
      alice,
      require_merge_request(pool, scope, mr.number),
      mr.version,
    )
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "-d", "refs/heads/feature"]),
    )
    assert_true(run_next_merge_job(pool, root))
    let failed = require_merge_request(pool, scope, mr.number)
    assert_eq(failed.job_status, "failed")
    assert_true(failed.job_error.contains("missing"), msg=failed.job_error)
    assert_eq(@gitops.branch_sha(git_dir, "master"), base)
    let revision = merge_revision(pool, mr)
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
    enqueue_merge(pool, scope, alice, mr, mr.version)
    let revision = merge_revision(pool, mr)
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
    enqueue_merge(pool, scope, alice, first, first.version)
    enqueue_merge(pool, scope, alice, second, second.version)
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
    submit_merge_review(pool, admin, mr, 1L, RequestChanges("Needs changes"))
    edit_merge_request(pool, scope, alice, mr, Draft)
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
      Close,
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
      merge_blocker(pool, scope, latest, merge_revision(pool, latest)).contains(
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
    enqueue_merge(pool, scope, alice, mr, 1L)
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
    submit_merge_review(pool, alice, mr, 1L, Approve(""))
    submit_merge_review(pool, admin, mr, 1L, RequestChanges("Please fix"))
    assert_eq(merge_review_counts(pool, scope, mr), (1L, 1L))
    assert_true(
      merge_blocker(pool, scope, mr, merge_revision(pool, mr)).contains(
        "Changes have been requested",
      ),
    )
    ignore(@test_support.merge_test_commit(git_dir, "self", first, "two"))
    let latest = refresh_merge_request(pool, scope, git_dir, mr)
    assert_eq(latest.version, 2L)
    assert_eq(merge_review_counts(pool, scope, latest), (0L, 0L))
    assert_eq(
      merge_list_metadata(pool, scope, [latest])[latest.id].approvals,
      0L,
    )
    try submit_merge_review(pool, alice, latest, 1L, Approve("")) catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale self approval accepted")
    }
    submit_merge_review(pool, alice, latest, 2L, Approve(""))
    ignore(@db_test.remove_team_member(pool, scope.team_id, alice.id))
    assert_eq(merge_review_counts(pool, scope, latest).0, 0L)
    assert_eq(
      merge_list_metadata(pool, scope, [latest])[latest.id].approvals,
      0L,
    )
    try submit_merge_review(pool, alice, latest, 2L, Approve("")) catch {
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
      start_merge_worker(pool, root, group)
      @async.sleep(30)
      enqueue_merge(pool, scope, alice, mr, 1L)
      @async.with_timeout(700, () => {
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
async test "start_merge_worker retries promptly after repository write lock contention" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let base = @gitops.branch_sha(git_dir, "master")
    ignore(@test_support.merge_test_commit(git_dir, "busy", base, "busy\n"))
    let mr = create_merge_request(
      pool, scope, git_dir, alice, "Busy retry", "", "busy", "master", false,
    )
    @async.with_task_group(group => {
      start_merge_worker(pool, root, group)
      @async.sleep(30)
      // Hold the repository write lock across enqueue_merge so the worker's
      // first woken attempt sees Busy instead of Idle.
      {
        let lock = @repository.repository_write_lock(root, repo)
        defer lock.close()
        enqueue_merge(pool, scope, alice, mr, 1L)
        @async.sleep(50)
      }
      @async.with_timeout(500, () => {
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
