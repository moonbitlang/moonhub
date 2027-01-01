///|
// Preserve other files while explicitly editing, adding or deleting workflows.
async fn merge_check_commit(
  dir : String,
  branch : String,
  parent : String,
  content : String,
  workflows? : Array[(String, String)],
) -> String {
  let entries = @domain.split_lines(@gitops.merge_git(dir, ["ls-tree", parent])).filter(line => {
      !line.has_suffix("\tREADME.md") &&
      !(workflows is Some(_) && line.has_suffix("\t.github"))
    },
  )
  if workflows is Some(files) && !files.is_empty() {
    let workflow_entries : Array[String] = []
    for (name, source) in files {
      let blob = @gitops.merge_git(
          dir,
          ["hash-object", "-w", "--stdin"],
          input=source,
        )
        .trim()
        .to_owned()
      workflow_entries.push("100644 blob \{blob}\t\{name}\n")
    }
    let workflows_tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input=workflow_entries.join(""),
      )
      .trim()
      .to_owned()
    let github = @gitops.merge_git(
        dir,
        ["mktree"],
        input="040000 tree \{workflows_tree}\tworkflows\n",
      )
      .trim()
      .to_owned()
    entries.push("040000 tree \{github}\t.github")
  }
  let blob = @gitops.merge_git(
      dir,
      ["hash-object", "-w", "--stdin"],
      input=content,
    )
    .trim()
    .to_owned()
  entries.push("100644 blob \{blob}\tREADME.md")
  let tree = @gitops.merge_git(dir, ["mktree"], input=entries.join("\n") + "\n")
    .trim()
    .to_owned()
  let commit = @gitops.merge_git(dir, [
      "commit-tree",
      tree,
      "-p",
      parent,
      "-m",
      "Update " + branch,
    ])
    .trim()
    .to_owned()
  ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/" + branch, commit]))
  commit
}

///|
async fn with_merge_check_fixture(
  f : async (
    @database.Database,
    String,
    @repository.RepositoryScope,
    @domain.CurrentUser,
    @collaboration.MergeRequest,
  ) -> Unit,
  workflow~ : String = @test_support.single_job_workflow,
  source_workflow~ : String? = None,
  extra_workflows~ : Array[(String, String)] = [],
  required~ : Bool = true,
  check_policy~ : String = "candidate",
  authorize~ : Bool = true,
  org~ : Bool = false,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let repo = if org {
      @test_support.move_demo_to_workshop(pool, root)
    } else {
      protocol_repo
    }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    // Ordinary source edits retain workflows; deletion is tested explicitly.
    ignore(
      merge_check_commit(
        dir,
        "feature",
        base,
        "MR source\n",
        workflows=[("build.yml", source_workflow.unwrap_or(workflow))] +
          extra_workflows,
      ),
    )
    if required {
      @collaboration.save_branch_rule(
        pool,
        scope,
        dir,
        actor,
        "master",
        Protect({
          approvals: 0L,
          checks: [
            @collaboration.parse_required_check(".github/workflows/build.yml"),
          ],
          allow_self_approval: false,
          merge_queue: Clear,
        }),
        check_policy~,
      )
    }
    let mr = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Check integration",
      "",
      "feature",
      "master",
      false,
      authorize_checks=authorize,
    )
    f(pool, root, scope, actor, mr)
  })
}

///|
let pull_request_workflow : String =
  #|name: MR CI
  #|on:
  #|  pull_request:
  #|    types: [opened, reopened, synchronize]
  #|jobs:
  #|  test:
  #|    runs-on: [self-hosted, linux]
  #|    steps:
  #|      - uses: actions/checkout@v4
  #|      - run: test -f README.md

///|
async test "pull request workflows discover without branch rules deduplicate and remain optional" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      poll_merge_checks(pool, root)
      poll_merge_checks(pool, root)
      let runs = @runtime.list_runs(pool, actor, protocol_repo)
      assert_eq(runs.length(), 1)
      assert_eq(runs[0].workflow_source, pull_request_workflow)
      assert_false(@collaboration.merge_checks(pool, mr)[0].required)
      let coordinator = merge_check_provider(pool)
      let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
      assert_eq(assignment.version, @protocol.assignment_version)
      assert_true(
        assignment.job.steps[0].kind is Action(a) &&
        a.reference.render() == "actions/checkout@v4",
      )
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(coordinator.runtime.start(id, token, 1))
      ignore(
        coordinator.runtime.complete(
          id,
          token,
          completion(conclusion="failure"),
        ),
      )
      assert_eq(
        @collaboration.merge_blocker(
          pool,
          scope,
          mr,
          @collaboration.current_comparison(mr),
        ),
        "",
      )
    },
    workflow=pull_request_workflow,
    required=false,
  )
}

///|
async test "pull request checks run workflows that also declare merge_group" {
  let workflow = @test_support.single_job_workflow.replace_all(
    old="on: workflow_dispatch",
    new="on: [pull_request, merge_group]",
  )
  with_merge_check_fixture(
    (pool, root, _, actor, _) => {
      poll_merge_checks(pool, root)
      let runs = @runtime.list_runs(pool, actor, protocol_repo)
      assert_eq(runs.length(), 1)
      assert_eq(runs[0].context.unwrap().event_name, "pull_request")
      let coordinator = merge_check_provider(pool)
      let (assignment, _) = claim_dag_attempt(coordinator, provider_secret)
      assert_eq(assignment.job.context.event_name, Some("pull_request"))
    },
    workflow~,
    source_workflow=Some(workflow),
    required=false,
  )
}

///|
async test "pull request execution approval survives discovery but not a new source or reopen generation" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      assert_eq(
        @collaboration.merge_checks(pool, mr)[0].state,
        "awaiting_approval",
      )
      assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
      @collaboration.approve_merge_checks(pool, scope, dir, actor, mr)
      poll_merge_checks(pool, root)
      let coordinator = merge_check_provider(pool)
      let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(coordinator.runtime.start(id, token, 1))
      let source = merge_check_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "feature"),
        "new source\n",
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(latest.head_sha != mr.head_sha)
      assert_true(coordinator.runtime.heartbeat(id, token, 1).cancel_requested)
      assert_eq(
        @collaboration.merge_checks(pool, latest)[0].state,
        "awaiting_approval",
      )
      // Manager push authorization works without push workflows or branch rules.
      let next = merge_check_commit(dir, "feature", source, "manager source\n")
      @repository.record_received_transaction(
        pool,
        actor,
        scope.repo,
        "d".repeat(32),
        "prepared",
        "\{source} \{next} refs/heads/feature",
      )
      @repository.record_received_transaction(
        pool,
        actor,
        scope.repo,
        "d".repeat(32),
        "committed",
        "\{source} \{next} refs/heads/feature",
      )
      poll_merge_checks(pool, root)
      let pushed = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(@collaboration.merge_checks(pool, pushed)[0].state, "queued")
      @collaboration.edit_merge_request(pool, scope, actor, pushed, Close(dir))
      poll_merge_checks(pool, root)
      let closed = @collaboration.require_merge_request(pool, scope, mr.number)
      ignore(
        @collaboration.activate_merge_request(
          pool,
          scope,
          scope.repo.git_dir(root),
          actor,
          closed,
          closed.edit_version,
          Reopen,
        ),
      )
      poll_merge_checks(pool, root)
      let reopened = @collaboration.require_merge_request(
        pool,
        scope,
        mr.number,
      )
      assert_true(
        @collaboration.merge_checks(pool, reopened)[0].run_number is Some(_),
      )
    },
    workflow=pull_request_workflow,
    required=false,
    authorize=false,
  )
}

///|
async test "pull request types filter opening and fire on source update and reopening" {
  let source = pull_request_workflow.replace_all(
    old="[opened, reopened, synchronize]",
    new="[reopened, synchronize]",
  )
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      assert_true(@collaboration.merge_checks(pool, mr).is_empty())
      ignore(
        merge_check_commit(
          dir,
          "feature",
          @gitops.branch_sha(dir, "feature"),
          "synchronize\n",
        ),
      )
      poll_merge_checks(pool, root)
      let updated = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(
        @collaboration.merge_checks(pool, updated)[0].state,
        "awaiting_approval",
      )
      @collaboration.edit_merge_request(pool, scope, actor, updated, Close(dir))
      let closed = @collaboration.require_merge_request(pool, scope, mr.number)
      ignore(
        @collaboration.activate_merge_request(
          pool,
          scope,
          scope.repo.git_dir(root),
          actor,
          closed,
          closed.edit_version,
          Reopen,
        ),
      )
      let reopened = @collaboration.require_merge_request(
        pool,
        scope,
        mr.number,
      )
      @collaboration.prepare_merge_checks(pool, scope, dir, reopened, actor~)
      poll_merge_checks(pool, root)
      assert_eq(@collaboration.merge_checks(pool, reopened)[0].state, "queued")
    },
    workflow=source,
    required=false,
  )
}

///|
async fn poll_merge_checks(pool : @database.Database, root : String) -> Unit {
  ignore(@db_test.poll_merge_checks_now(pool))
  while @collaboration.refresh_next_merge_request(
          pool,
          root,
          request_run_cancellation=request_merge_check_run_cancellation,
        ) {

  }
  assert_true(run_next_merge_check(pool, root))
}

///|
async test "retargeting cancels old execution and rebuilds required checks with a new base context" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/release", base]))
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "release",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/build.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    poll_merge_checks(pool, root)
    let old_run = @runtime.list_runs(pool, actor, protocol_repo)[0]
    let coordinator = merge_check_provider(pool)
    let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
    let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(coordinator.runtime.start(attempt, token, 1))
    @collaboration.update_merge_request(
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
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_true(current.target != mr.target)
    poll_merge_checks(pool, root)
    assert_eq(
      @collaboration.merge_checks(pool, current)[0].state,
      "awaiting_approval",
    )
    {
      assert_true((@db_test.cancellation_requested(pool, old_run.id) : Bool))
      // Simulate a late provider result from the old comparison.
      ignore(@db_test.succeed_run(pool, old_run.id))
    }
    assert_eq(
      @collaboration.merge_checks(pool, current)[0].state,
      "awaiting_approval",
    )
    assert_false(
      @collaboration.merge_blocker(
        pool,
        scope,
        current,
        @collaboration.current_comparison(current),
      ).is_empty(),
    )
    @collaboration.approve_merge_checks(pool, scope, dir, actor, current)
    poll_merge_checks(pool, root)
    let new_run = @runtime.list_runs(pool, actor, protocol_repo)[0]
    assert_true(new_run.number != old_run.number)
    assert_true(
      new_run.context is Some({ base_ref: "release", head_ref: "feature", .. }),
    )
    assert_true(old_run.context is Some({ base_ref: "master", .. }))
    assert_eq(@collaboration.merge_checks(pool, current)[0].state, "queued")
    assert_eq(
      @runtime.merge_check_context(pool, actor, protocol_repo, new_run.number).unwrap().target_branch,
      "release",
    )
  })
}

///|
async test "retargeting selects the new target required workflows and reports missing files" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    ignore(
      @gitops.merge_git(dir, [
        "update-ref",
        "refs/heads/release",
        @gitops.branch_sha(dir, "master"),
      ]),
    )
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "release",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/release.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    poll_merge_checks(pool, root)
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    assert_eq(
      @collaboration.merge_blocker(
        pool,
        scope,
        mr,
        @collaboration.current_comparison(mr),
      ),
      "",
    )
    @collaboration.update_merge_request(
      pool,
      scope,
      dir,
      actor,
      mr,
      mr.title,
      mr.description,
      "release",
      @ids.MergeEditVersion::new(1L),
      observed={
        range: observed_range(mr),
        target_sha: mr.target_sha.unwrap(),
      },
    )
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    poll_merge_checks(pool, root)
    let checks = @collaboration.merge_checks(pool, current)
    assert_eq(checks.length(), 1)
    assert_eq(checks[0].workflow_path, ".github/workflows/release.yml")
    assert_eq(checks[0].state, "error")
    assert_false(
      @collaboration.merge_blocker(
        pool,
        scope,
        current,
        @collaboration.current_comparison(current),
      ).is_empty(),
    )
    assert_eq(@collaboration.merge_checks(pool, mr)[0].conclusion, "success")
  })
}

///|
async fn merge_check_provider(
  pool : @database.Database,
  repo~ : @domain.RepoId = protocol_repo,
) -> PipelineFixture {
  let coordinator = test_services(pool)
  ignore(
    coordinator.runtime.create_provider(
      @identity.active_user_by_name(pool, "admin"),
      "mr-provider",
      provider_secret,
      ["self-hosted", "linux"],
      [repo],
    ),
  )
  coordinator
}

///|
async fn finish_merge_check(
  coordinator : PipelineFixture,
  result~ : String = "success",
) -> Unit {
  let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
  let id = @runtime.parse_attempt_id(assignment.attempt_id)
  ignore(coordinator.runtime.start(id, token, 1))
  ignore(coordinator.runtime.complete(id, token, completion(conclusion=result)))
}

///|
async fn record_merge_check_ref_update(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  branch : String,
  previous : String,
  next : String,
) -> Unit {
  let key = @identity.random_hex(16)
  for phase in ["prepared", "committed"] {
    @repository.record_received_transaction(
      pool,
      actor,
      protocol_repo,
      key,
      phase,
      "\{previous} \{next} refs/heads/\{branch}\n",
      workflow_events=false,
    )
  }
}

///|
async test "busy repository write lock promptly retries the current merge check" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    poll_merge_checks(pool, root)
    let dir = protocol_repo.git_dir(root)
    let previous = @gitops.branch_sha(dir, mr.source)
    let next = merge_check_commit(dir, mr.source, previous, "New source\n")
    record_merge_check_ref_update(pool, actor, mr.source, previous, next)
    assert_true(
      @collaboration.refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation=request_merge_check_run_cancellation,
      ),
    )
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_true(current.head_sha != mr.head_sha)
    assert_eq(@collaboration.current_comparison(current).source_sha, next)
    @collaboration.approve_merge_checks(pool, scope, dir, actor, current)
    {
      let lock = @repository.repository_write_lock(root, protocol_repo)
      defer lock.close()
      assert_true(run_next_merge_check(pool, root))
      {
        let row = @db_test.merge_poll_deadline(pool, mr.id)
        let deadline : Int64 = row.checks_poll_after
        let now : Int64 = row.now
        assert_true(deadline > 0L && deadline <= now + 1L)
      }
      assert_true(
        @collaboration.merge_checks(pool, current)[0].run_number is None,
      )
    }

    @async.with_timeout(5000, () => {
      while !run_next_merge_check(pool, root) {
        @async.sleep(25)
      }
    })
    let checks = @collaboration.merge_checks(pool, current)
    assert_eq(checks.length(), 1)
    assert_true(checks[0].run_number is Some(_))
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 2)
  })
}

///|
async test "busy merge check retry preserves a newer approval's immediate polling" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let attempt = {
      ignore(@db_test.reset_check_poll(pool, mr.id))
      @queries.claim_check(pool, mr.id).unwrap()
    }
    @collaboration.approve_merge_checks(
      pool,
      scope,
      protocol_repo.git_dir(root),
      actor,
      mr,
    )
    defer_busy_merge_check(pool, attempt)
    let deadline : Int64 = @db_test.check_poll_time(pool, mr.id)
    assert_eq(deadline, 0L)
  })
}

///|
async test "completed merge check backs off idle polling and preserves newer approvals" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    poll_merge_checks(pool, root)
    {
      let row = @db_test.merge_poll_deadline(pool, mr.id)
      let deadline : Int64 = row.checks_poll_after
      let now : Int64 = row.now
      assert_true(deadline >= now + 50L && deadline <= now + 60L)
    }
    let attempt = {
      ignore(@db_test.reset_check_poll(pool, mr.id))
      @queries.claim_check(pool, mr.id).unwrap()
    }
    @collaboration.approve_merge_checks(
      pool,
      scope,
      protocol_repo.git_dir(root),
      actor,
      mr,
    )
    ignore(@queries.finish_check(pool, attempt))
    let deadline : Int64 = @db_test.check_poll_time(pool, mr.id)
    assert_eq(deadline, 0L)
  })
}

///|
async fn second_merge_check_provider(
  coordinator : PipelineFixture,
  actor : @domain.CurrentUser,
) -> String {
  let token = @identity.random_hex(32)
  ignore(
    coordinator.runtime.create_provider(
      actor,
      "mr-second-provider",
      token,
      ["self-hosted", "linux"],
      [protocol_repo],
    ),
  )
  token
}

///|
async test "publishing an unavailable MR comparison stops claims and renewals before Pipeline cleanup" {
  for unavailable in ["source", "target", "unrelated"] {
    with_merge_check_fixture(
      (pool, root, scope, actor, mr) => {
        let dir = protocol_repo.git_dir(root)
        poll_merge_checks(pool, root)
        let coordinator = merge_check_provider(pool)
        let second_provider = second_merge_check_provider(
          coordinator,
          @identity.active_user_by_name(pool, "admin"),
        )
        let (assignment, token) = claim_dag_attempt(
          coordinator, provider_secret,
        )
        let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
        assert_false(
          coordinator.runtime.start(attempt, token, 1).cancel_requested,
        )
        assert_false(
          coordinator.runtime.heartbeat(attempt, token, 1).cancel_requested,
        )

        let branch = if unavailable == "target" { mr.target } else { mr.source }
        let previous = @gitops.branch_sha(dir, branch)
        let next = if unavailable == "unrelated" {
          let tree = @gitops.merge_git(dir, ["rev-parse", previous + "^{tree}"])
            .trim()
            .to_owned()
          let unrelated = @gitops.merge_git(dir, [
              "commit-tree", tree, "-m", "An unrelated root",
            ])
            .trim()
            .to_owned()
          ignore(
            @gitops.merge_git(dir, [
              "update-ref",
              "refs/heads/" + branch,
              unrelated,
            ]),
          )
          unrelated
        } else {
          ignore(
            @gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/" + branch]),
          )
          "0".repeat(previous.length())
        }
        record_merge_check_ref_update(pool, actor, branch, previous, next)
        let pending = @collaboration.require_merge_request(
          pool,
          scope,
          mr.number,
        )
        assert_eq(@collaboration.merge_comparison_status(pending), "pending")
        if unavailable != "target" {
          assert_true(
            coordinator.runtime.claim(second_provider, claim_request()) is None,
          )
          assert_true(
            coordinator.runtime.heartbeat(attempt, token, 1).cancel_requested,
          )
        }
        assert_true(
          @collaboration.refresh_next_merge_request(
            pool,
            root,
            request_run_cancellation=request_merge_check_run_cancellation,
          ),
        )
        let missing = @collaboration.require_merge_request(
          pool,
          scope,
          mr.number,
        )
        assert_eq(
          @collaboration.merge_comparison_status(missing),
          if unavailable == "unrelated" {
            "comparison_unavailable"
          } else {
            "branches_unavailable"
          },
        )
        assert_eq(missing.range_activity_id, mr.range_activity_id)
        assert_true(
          @runtime.get_run(
            pool,
            actor,
            protocol_repo,
            @runtime.RunNumber::new(2L),
          ).state
          is Queued,
        )
        assert_true(
          coordinator.runtime.claim(second_provider, claim_request()) is None,
        )
        assert_true(
          coordinator.runtime.heartbeat(attempt, token, 1).cancel_requested,
        )

        if unavailable == "unrelated" {
          let restored_sha = merge_check_commit(
            dir, branch, previous, "A new source\n",
          )
          record_merge_check_ref_update(pool, actor, branch, next, restored_sha)
          poll_merge_checks(pool, root)
          let restored = @collaboration.require_merge_request(
            pool,
            scope,
            mr.number,
          )
          assert_eq(@collaboration.merge_comparison_status(restored), "current")
          assert_true(restored.head_sha != mr.head_sha)
          assert_eq(
            @collaboration.current_comparison(restored).source_sha,
            restored_sha,
          )
          assert_eq(
            @collaboration.comparison_for_activity(
              pool,
              restored,
              version=mr.range_activity_id,
            ).source_sha,
            previous,
          )
          assert_true(
            @runtime.get_run(
              pool,
              actor,
              protocol_repo,
              @runtime.RunNumber::new(2L),
            ).state
            is Completed(Cancelled),
          )
        }
      },
      extra_workflows=[("optional.yml", pull_request_workflow)],
    )
  }
}

///|
async test "same-SHA recovery fences old runs and requires fresh approval for unstarted checks" {
  for legacy in [false, true] {
    with_merge_check_fixture(
      (pool, root, scope, actor, mr) => {
        let dir = protocol_repo.git_dir(root)
        poll_merge_checks(pool, root)
        let coordinator = merge_check_provider(pool)
        let second_provider = second_merge_check_provider(
          coordinator,
          @identity.active_user_by_name(pool, "admin"),
        )
        finish_merge_check(coordinator)
        let (assignment, token) = claim_dag_attempt(
          coordinator, provider_secret,
        )
        let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
        ignore(coordinator.runtime.start(attempt, token, 1))
        for
          (path, state) in [
            (".github/workflows/pending.yml", "pending"),
            (".github/workflows/approval.yml", "awaiting_approval"),
          ] {
          ignore(
            @db_test.seed_pending_check(
              pool,
              mr.id,
              mr.range_activity_id,
              mr.check_generation,
              path,
              state,
            ),
          )
        }

        let revision = @collaboration.current_comparison(mr)
        let sha = revision.source_sha
        let zero = "0".repeat(sha.length())
        ignore(
          @gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/" + mr.source]),
        )
        record_merge_check_ref_update(pool, actor, mr.source, sha, zero)
        if legacy {
          // Simulate publication by an older process, before cancellation
          // requests and preparation errors were written with the state.
          ignore(@db_test.mark_branches_unavailable(pool, mr.id))
          assert_true(
            coordinator.runtime.claim(second_provider, claim_request()) is None,
          )
          assert_true(
            coordinator.runtime.heartbeat(attempt, token, 1).cancel_requested,
          )
        } else {
          assert_true(
            @collaboration.refresh_next_merge_request(
              pool,
              root,
              request_run_cancellation=request_merge_check_run_cancellation,
            ),
          )
        }

        ignore(
          @gitops.merge_git(dir, ["update-ref", "refs/heads/" + mr.source, sha]),
        )
        record_merge_check_ref_update(pool, actor, mr.source, zero, sha)
        try
          @collaboration.approve_merge_checks(pool, scope, dir, actor, mr)
        catch {
          @domain.StaleVersion(_) => ()
          err => raise err
        } noraise {
          _ => fail("check approval accepted before comparison recovery")
        }
        try
          rerun_run(
            pool,
            root,
            actor,
            protocol_repo,
            @runtime.RunNumber::new(1L),
          )
        catch {
          @domain.BadRequest(_) => ()
          err => raise err
        } noraise {
          _ => fail("check rerun accepted before comparison recovery")
        }
        assert_true(
          @collaboration.refresh_next_merge_request(
            pool,
            root,
            request_run_cancellation=request_merge_check_run_cancellation,
          ),
        )
        let restored = @collaboration.require_merge_request(
          pool,
          scope,
          mr.number,
        )
        assert_eq(@collaboration.merge_comparison_status(restored), "current")
        assert_eq(restored.range_activity_id, mr.range_activity_id)
        assert_eq(@collaboration.current_comparison(restored).source_sha, sha)
        assert_true(
          @runtime.get_run(
            pool,
            actor,
            protocol_repo,
            @runtime.RunNumber::new(3L),
          ).state
          is Queued,
        )
        assert_true(
          coordinator.runtime.claim(second_provider, claim_request()) is None,
        )
        assert_true(
          coordinator.runtime.heartbeat(attempt, token, 1).cancel_requested,
        )
        {
          let lock = @repository.repository_write_lock(root, protocol_repo)
          defer lock.close()
          assert_true(run_next_merge_check(pool, root))
          assert_true(
            @runtime.get_run(
              pool,
              actor,
              protocol_repo,
              @runtime.RunNumber::new(3L),
            ).state
            is Completed(Cancelled),
          )
        }
        ignore(coordinator.runtime.complete(attempt, token, completion()))
        assert_true(
          @runtime.get_run(
            pool,
            actor,
            protocol_repo,
            @runtime.RunNumber::new(2L),
          ).state
          is Completed(Cancelled),
        )
        assert_true(
          @runtime.get_run(
            pool,
            actor,
            protocol_repo,
            @runtime.RunNumber::new(1L),
          ).state
          is Completed(Success),
        )

        poll_merge_checks(pool, root)
        assert_true(restored.check_generation > mr.check_generation)
        let fresh = @collaboration.merge_checks(pool, restored)
        assert_eq(fresh.length(), 3)
        // This fixture restores the branch without publishing a workflow
        // event, so the old execution grant cannot authorize the new batch.
        for check in fresh {
          assert_eq(check.state, "awaiting_approval", msg=check.error)
          assert_true(check.run_number is None)
        }
        @collaboration.approve_merge_checks(pool, scope, dir, actor, restored)
        poll_merge_checks(pool, root)
        for check in @collaboration.merge_checks(pool, restored) {
          assert_true(check.run_number is Some(n) && n.0 > 3L)
        }
        try
          rerun_run(
            pool,
            root,
            actor,
            protocol_repo,
            @runtime.RunNumber::new(1L),
          )
        catch {
          @domain.BadRequest(_) => ()
          err => raise err
        } noraise {
          _ => fail("obsolete run was allowed to replace a restored check")
        }
      },
      extra_workflows=[
        ("running.yml", pull_request_workflow),
        ("queued.yml", pull_request_workflow),
        ("approval.yml", @test_support.single_job_workflow),
        ("pending.yml", @test_support.single_job_workflow),
      ],
    )
  }
}

///|
async test "MR checks pin merged trees and workflows deduplicate and gate actual merges" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    let revision = @collaboration.current_comparison(mr)
    assert_true(
      @collaboration.merge_blocker(pool, scope, mr, revision).has_prefix(
        "Required check",
      ),
    )
    try
      @collaboration.enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        mr.number,
        observed_merge(mr),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("unchecked merge queued")
    }
    ignore(
      @gitops.run_git(dir, ["replace", revision.source_sha, revision.target_sha]),
    )
    let workflow_blob = @gitops.merge_git(dir, [
        "rev-parse",
        revision.source_sha + ":.github/workflows/build.yml",
      ])
      .trim()
      .to_owned()
    let decoy = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="invalid workflow",
      )
      .trim()
      .to_owned()
    ignore(@gitops.run_git(dir, ["replace", workflow_blob, decoy]))
    assert_true(
      changed_paths(dir, revision.base_sha, revision.source_sha)
      .unwrap()
      .contains("README.md"),
    )
    poll_merge_checks(pool, root)
    poll_merge_checks(pool, root)
    let runs = @runtime.list_runs(pool, actor, protocol_repo)
    assert_eq(
      runs.length(),
      1,
      msg=@collaboration.merge_checks(pool, mr)
        .map(check => check.state + ": " + check.error)
        .join("; "),
    )
    let run = runs[0]
    assert_eq(run.workflow_source, @test_support.single_job_workflow)
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", run.commit_sha + "^{tree}"])
      .trim()
      .to_owned(),
      revision.merge_tree,
    )
    assert_eq(
      @gitops.merge_git(dir, ["show", "-s", "--format=%P", run.commit_sha])
      .trim()
      .to_owned(),
      revision.target_sha + " " + revision.source_sha,
    )
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", run.source_ref]).trim().to_owned(),
      run.commit_sha,
    )
    let coordinator = merge_check_provider(pool)
    ignore(
      @gitops.run_git(dir, ["replace", run.commit_sha, revision.target_sha]),
    )
    let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(coordinator.runtime.start(id, token, 1))
    let archive = @utf8.decode_lossy(
      coordinator.runtime.read_source(root, id, token),
    )
    assert_true(archive.contains("MR source\n"))
    assert_true(archive.contains(@test_support.single_job_workflow))
    ignore(coordinator.runtime.complete(id, token, completion()))
    assert_eq(@collaboration.merge_checks(pool, mr)[0].conclusion, "success")
    assert_eq(@collaboration.merge_blocker(pool, scope, mr, revision), "")
    @collaboration.enqueue_merge(
      pool,
      scope,
      dir,
      actor,
      mr.number,
      observed_merge(mr),
    )
    assert_true(@collaboration.run_next_merge_job(pool, root))
    let merged = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged", msg=merged.job_error)
    assert_eq(
      @gitops.run_git(dir, ["show", "master:README.md"], object_mode=RawObjects),
      "MR source\n",
    )
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", merged.merged_sha + "^{tree}"])
      .trim()
      .to_owned(),
      revision.merge_tree,
    )
  })
}

///|
async test "MR full reruns can use older attempts without reusing their results" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    poll_merge_checks(pool, root)
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    let previous = @runtime.list_runs(pool, actor, protocol_repo)[0]
    let next = rerun_run(pool, root, actor, protocol_repo, previous.number)
    assert_eq(next.commit_sha, previous.commit_sha)
    assert_eq(next.workflow_source, previous.workflow_source)
    let revision = @collaboration.current_comparison(mr)
    assert_false(
      @collaboration.merge_blocker(pool, scope, mr, revision).is_empty(),
    )
    try rerun_run(pool, root, actor, protocol_repo, previous.number) catch {
      @domain.BadRequest(message~) =>
        assert_true(
          message.contains("newer attempt of this check is queued or running"),
        )
      err => raise err
    } noraise {
      _ => fail("rerun accepted while a newer attempt was active")
    }
    finish_merge_check(coordinator, result="failure")
    assert_eq(@collaboration.merge_checks(pool, mr)[0].conclusion, "failure")
    assert_false(
      @collaboration.merge_blocker(pool, scope, mr, revision).is_empty(),
    )
    // A late repeat of an old terminal update cannot restore the old green.
    ignore(@db_test.succeed_run(pool, previous.id))
    assert_eq(@collaboration.merge_checks(pool, mr)[0].conclusion, "failure")
    try
      rerun_run(
        pool,
        root,
        actor,
        protocol_repo,
        previous.number,
        selection=FailedJobs,
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(
          message.contains("Rerun failed jobs from the latest attempt"),
        )
      err => raise err
    } noraise {
      _ => fail("rerun reused an older attempt's successful results")
    }
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].run_number,
      Some(next.number),
    )
    let third = rerun_run(pool, root, actor, protocol_repo, previous.number)
    assert_eq(third.public_id, previous.public_id)
    assert_eq(third.run_attempt.0, next.run_attempt.0 + 1L)
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].run_number,
      Some(third.number),
    )
    finish_merge_check(coordinator)
    assert_eq(@collaboration.merge_blocker(pool, scope, mr, revision), "")
  })
}

///|
async test "MR rerun with current runner configuration adopts the new image and gates the same candidate" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    poll_merge_checks(pool, root)
    let c = test_services(pool)
    let admin = @identity.active_user_by_name(pool, "admin")
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      provider_secret,
      ["self-hosted", "linux", "x64"],
      [protocol_repo],
    )
    ignore(
      c.runtime.register_runner(
        provider_secret,
        control_registration(mode="vm"),
      ),
    )
    ignore(c.runtime.sync_provider("b".repeat(64), environment_sync(1L)))
    let original_image = fixture_environment("ubuntu", "ubuntu-24.04", "a")
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      1L,
      [original_image],
      "ubuntu",
    )
    let profiles = c.runtime.sync_provider("b".repeat(64), environment_sync(2L)).environments.unwrap()
    let worker = "c".repeat(64)
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "one",
        token: worker,
      }),
    )
    ignore(c.runtime.sync_worker(worker, environment_ready(2L, profiles)))
    let first_token = "d".repeat(64)
    let first = c.runtime
      .claim(worker, {
        ..claim_request(secret=first_token),
        environments: Some(profiles.map(profile => profile.id)),
      })
      .unwrap()
    assert_eq(first.environment, Some(original_image))
    let first_id = @runtime.parse_attempt_id(first.attempt_id)
    ignore(c.runtime.start(first_id, first_token, 1))
    ignore(
      c.runtime.complete(
        first_id,
        first_token,
        completion(conclusion="failure"),
      ),
    )
    let original = @runtime.list_runs(pool, actor, protocol_repo)[0]
    let change = number => {
      c.runtime.rerun_environment_changes(actor, protocol_repo, [number])[number]
    }
    assert_true(change(original.number) is Unchanged)
    let alternate = c.runtime.create_provider(
      admin,
      "alternate",
      "9".repeat(64),
      ["self-hosted", "linux"],
      [protocol_repo],
    )
    assert_true(change(original.number) is MayChange)
    c.runtime.set_provider_paused(admin, alternate.id, true)
    assert_true(change(original.number) is Unchanged)
    let new_image = fixture_environment("new-ubuntu", "ubuntu-24.04", "e")
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      2L,
      [original_image, new_image],
      "new-ubuntu",
    )
    let both = c.runtime.sync_provider("b".repeat(64), environment_sync(3L)).environments.unwrap()
    ignore(c.runtime.sync_worker(worker, environment_ready(3L, both)))
    assert_true(change(original.number) is Changed)
    let replay = rerun_run(
      pool,
      root,
      actor,
      protocol_repo,
      original.number,
      expected_mr=Some(mr.number),
      selection=AllJobsOnSavedRunner,
    )
    let replay_token = "7".repeat(64)
    let replay_claim = c.runtime
      .claim(worker, {
        ..claim_request(id="2", secret=replay_token),
        environments: Some(both.map(profile => profile.id)),
      })
      .unwrap()
    assert_eq(replay_claim.environment, Some(original_image))
    let replay_id = @runtime.parse_attempt_id(replay_claim.attempt_id)
    ignore(c.runtime.start(replay_id, replay_token, 1))
    ignore(
      c.runtime.complete(
        replay_id,
        replay_token,
        completion(conclusion="failure"),
      ),
    )
    c.runtime.save_provider_environments(
      admin,
      provider.id,
      3L,
      [new_image],
      "new-ubuntu",
    )
    let changed = c.runtime.sync_provider("b".repeat(64), environment_sync(4L)).environments.unwrap()
    ignore(c.runtime.sync_worker(worker, environment_ready(4L, changed)))
    assert_true(change(replay.number) is SavedUnavailable)
    try
      rerun_run(
        pool,
        root,
        actor,
        protocol_repo,
        replay.number,
        selection=AllJobsOnSavedRunner,
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("no longer available"))
      err => raise err
    } noraise {
      _ => fail("reran with an unavailable saved image")
    }
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].run_number,
      Some(replay.number),
    )
    let rerun = rerun_run(pool, root, actor, protocol_repo, replay.number)
    assert_eq(rerun.commit_sha, original.commit_sha)
    assert_eq(rerun.workflow_source, original.workflow_source)
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(current.range_activity_id, mr.range_activity_id)
    assert_eq(
      @collaboration.merge_checks(pool, current)[0].run_number,
      Some(rerun.number),
    )
    let revision = @collaboration.current_comparison(current)
    assert_false(
      @collaboration.merge_blocker(pool, scope, current, revision).is_empty(),
    )
    let second_token = "f".repeat(64)
    let second = c.runtime
      .claim(worker, {
        ..claim_request(id="3", secret=second_token),
        environments: Some(changed.map(profile => profile.id)),
      })
      .unwrap()
    assert_eq(second.environment, Some(new_image))
    let second_id = @runtime.parse_attempt_id(second.attempt_id)
    ignore(c.runtime.start(second_id, second_token, 1))
    ignore(c.runtime.complete(second_id, second_token, completion()))
    assert_eq(@collaboration.merge_blocker(pool, scope, current, revision), "")
    assert_eq(
      c.runtime.job_environments(actor, protocol_repo, original.number)["build"],
      original_image,
    )
  })
}

///|
async test "MR source changes cancel active checks and need explicit approval for untrusted pushes" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    poll_merge_checks(pool, root)
    let coordinator = merge_check_provider(pool)
    let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(coordinator.runtime.start(id, token, 1))
    ignore(
      merge_check_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "feature"),
        "changed\n",
      ),
    )
    poll_merge_checks(pool, root)
    let latest = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_true(latest.head_sha != mr.head_sha)
    assert_eq(
      @collaboration.merge_checks(pool, latest)[0].state,
      "awaiting_approval",
    )
    assert_true(coordinator.runtime.heartbeat(id, token, 1).cancel_requested)
    ignore(coordinator.runtime.complete(id, token, completion()))
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, @runtime.RunNumber::new(1L)).state
      is Completed(Cancelled),
    )
    assert_true(
      coordinator.runtime.claim(
        provider_secret,
        claim_request(id="3", secret="e".repeat(64)),
      )
      is None,
    )
    ignore(@db_test.add_bob_to_alice(pool))
    let bob = @identity.active_user_by_name(pool, "bob")
    try
      @collaboration.approve_merge_checks(pool, scope, dir, bob, latest)
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("member approved execution")
    }
    try @collaboration.approve_merge_checks(pool, scope, dir, actor, mr) catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale approval accepted")
    }
    @collaboration.approve_merge_checks(pool, scope, dir, actor, latest)
    poll_merge_checks(pool, root)
    finish_merge_check(coordinator)
    assert_eq(
      @collaboration.merge_blocker(
        pool,
        scope,
        latest,
        @collaboration.current_comparison(latest),
      ),
      "",
    )
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 2)
  })
}

///|
async test "MR draft close and policy changes fence queued checks immediately" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    poll_merge_checks(pool, root)
    let coordinator = merge_check_provider(pool)
    @collaboration.edit_merge_request(pool, scope, actor, mr, Draft(dir))
    assert_true(
      coordinator.runtime.claim(provider_secret, claim_request()) is None,
    )
    poll_merge_checks(pool, root)
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, @runtime.RunNumber::new(1L)).state
      is Completed(Cancelled),
    )
    let draft = @collaboration.require_merge_request(pool, scope, mr.number)
    ignore(
      @collaboration.activate_merge_request(
        pool,
        scope,
        scope.repo.git_dir(root),
        actor,
        draft,
        draft.edit_version,
        MarkReady,
      ),
    )
    let ready = @collaboration.require_merge_request(pool, scope, mr.number)
    @collaboration.approve_merge_checks(pool, scope, dir, actor, ready)
    poll_merge_checks(pool, root)
    finish_merge_check(coordinator)
    @collaboration.edit_merge_request(pool, scope, actor, ready, Close(dir))
    let closed = @collaboration.require_merge_request(pool, scope, mr.number)
    ignore(
      @collaboration.activate_merge_request(
        pool,
        scope,
        scope.repo.git_dir(root),
        actor,
        closed,
        closed.edit_version,
        Reopen,
      ),
    )
    let reopened = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_false(
      @collaboration.merge_blocker(
        pool,
        scope,
        reopened,
        @collaboration.current_comparison(reopened),
      ).is_empty(),
    )
    @collaboration.approve_merge_checks(pool, scope, dir, actor, reopened)
    poll_merge_checks(pool, root)
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/other.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    assert_true(
      coordinator.runtime.claim(provider_secret, claim_request()) is None,
    )
    poll_merge_checks(pool, root)
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, @runtime.RunNumber::new(3L)).state
      is Completed(Cancelled),
    )
  })
}

///|
async test "MR worker and merge worker reject changed target and revoked permissions" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = scope.repo.git_dir(root)
      poll_merge_checks(pool, root)
      let coordinator = merge_check_provider(pool, repo=scope.repo)
      finish_merge_check(coordinator)
      @collaboration.enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        mr.number,
        observed_merge(mr),
      )
      let old = @gitops.branch_sha(dir, "master")
      let tree = @gitops.merge_git(dir, ["rev-parse", old + "^{tree}"])
        .trim()
        .to_owned()
      let next = @gitops.merge_git(dir, [
          "commit-tree", tree, "-p", old, "-m", "Target advanced",
        ])
        .trim()
        .to_owned()
      ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", next]))
      assert_true(@collaboration.run_next_merge_job(pool, root))
      assert_eq(@gitops.branch_sha(dir, "master"), next)
      assert_eq(
        @collaboration.require_merge_request(pool, scope, mr.number).job_status,
        "failed",
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(latest.target_sha != mr.target_sha)
      assert_eq(latest.head_sha, mr.head_sha)
      assert_false(
        @collaboration.merge_blocker(
          pool,
          scope,
          latest,
          @collaboration.current_comparison(latest),
        ).is_empty(),
      )
      assert_eq(@runtime.list_runs(pool, actor, scope.repo).length(), 2)
      coordinator.runtime.cancel_run(
        actor,
        scope.repo,
        @runtime.RunNumber::new(2L),
      )
      @collaboration.approve_merge_checks(pool, scope, dir, actor, latest)
      // Exercise revoked authorization on a fresh approved generation.
      @collaboration.edit_merge_request(pool, scope, actor, latest, Draft(dir))
      let draft = @collaboration.require_merge_request(pool, scope, mr.number)
      ignore(
        @collaboration.activate_merge_request(
          pool,
          scope,
          scope.repo.git_dir(root),
          actor,
          draft,
          draft.edit_version,
          MarkReady,
        ),
      )
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      @collaboration.approve_merge_checks(pool, scope, dir, actor, latest)
      @db_test.set_team_role(pool, scope.team_id, @db_test.alice_id, "member")
      poll_merge_checks(pool, root)
      assert_eq(@collaboration.merge_checks(pool, latest)[0].state, "error")
      assert_eq(@runtime.list_runs(pool, actor, scope.repo).length(), 2)
    },
    org=true,
  )
}

///|
async test "MR required workflows fail closed when config is absent and manager pushes authorize new versions" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    let old = @gitops.branch_sha(dir, "feature")
    let next = merge_check_commit(dir, "scratch", old, "push fixture\n")
    @repository.record_received_transaction(
      pool,
      actor,
      protocol_repo,
      "c".repeat(32),
      "prepared",
      "\{old} \{next} refs/heads/feature",
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/feature", next]))
    @repository.record_received_transaction(
      pool,
      actor,
      protocol_repo,
      "c".repeat(32),
      "committed",
      "\{old} \{next} refs/heads/feature",
    )
    poll_merge_checks(pool, root)
    let latest = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(@collaboration.merge_checks(pool, latest)[0].state, "queued")
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/missing.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    poll_merge_checks(pool, root)
    assert_eq(@collaboration.merge_checks(pool, latest)[0].state, "error")
    assert_false(
      @collaboration.merge_blocker(
        pool,
        scope,
        latest,
        @collaboration.current_comparison(latest),
      ).is_empty(),
    )
    poll_merge_checks(pool, root)
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
  })
}

///|
async test "pull request required checks keep the merge gate and target advances rerun the same approved source" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      assert_true(@collaboration.merge_checks(pool, mr)[0].required)
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
      let coordinator = merge_check_provider(pool)
      finish_merge_check(coordinator, result="failure")
      assert_true(
        @collaboration.merge_blocker(
          pool,
          scope,
          mr,
          @collaboration.current_comparison(mr),
        ).has_prefix("Required check"),
      )
      let target = @gitops.branch_sha(dir, "master")
      let tree = @gitops.merge_git(dir, ["rev-parse", target + "^{tree}"])
        .trim()
        .to_owned()
      let next = @gitops.merge_git(dir, [
          "commit-tree", tree, "-p", target, "-m", "target advances",
        ])
        .trim()
        .to_owned()
      ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", next]))
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(latest.target_sha != mr.target_sha)
      assert_eq(latest.head_sha, mr.head_sha)
      assert_eq(@collaboration.merge_checks(pool, latest)[0].state, "queued")
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 2)
      finish_merge_check(coordinator)
      assert_eq(
        @collaboration.merge_blocker(
          pool,
          scope,
          latest,
          @collaboration.current_comparison(latest),
        ),
        "",
      )
    },
    workflow=pull_request_workflow,
  )
}

///|
async test "optional pull request runs stop when their approving manager loses access" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      poll_merge_checks(pool, root)
      let coordinator = merge_check_provider(pool, repo=scope.repo)
      let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(coordinator.runtime.start(id, token, 1))
      @db_test.set_team_role(pool, scope.team_id, actor.id, "member")
      assert_true(coordinator.runtime.heartbeat(id, token, 1).cancel_requested)
      assert_false(@collaboration.merge_checks(pool, mr)[0].required)
    },
    workflow=pull_request_workflow,
    required=false,
    org=true,
  )
}

///|
async test "reopening discovers source changes made while closed as reopened then later pushes synchronize" {
  let workflow = pull_request_workflow.replace_all(
    old="[opened, reopened, synchronize]",
    new="[reopened]",
  )
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      @collaboration.edit_merge_request(pool, scope, actor, mr, Close(dir))
      ignore(
        merge_check_commit(
          dir,
          "feature",
          @gitops.branch_sha(dir, "feature"),
          "while closed\n",
        ),
      )
      let closed = @collaboration.require_merge_request(pool, scope, mr.number)
      ignore(
        @collaboration.activate_merge_request(
          pool,
          scope,
          scope.repo.git_dir(root),
          actor,
          closed,
          closed.edit_version,
          Reopen,
        ),
      )
      poll_merge_checks(pool, root)
      let reopened = @collaboration.require_merge_request(
        pool,
        scope,
        mr.number,
      )
      assert_true(reopened.head_sha != mr.head_sha)
      assert_eq(@collaboration.merge_checks(pool, reopened).length(), 1)
      ignore(
        merge_check_commit(
          dir,
          "feature",
          @gitops.branch_sha(dir, "feature"),
          "after reopen\n",
        ),
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(@collaboration.merge_checks(pool, latest).is_empty())
    },
    workflow~,
    required=false,
  )
}

///|
async test "oversized workflow records a preparation error without starving required checks" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, protocol_repo)
    let dir = protocol_repo.git_dir(root)
    let workflow_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input=@test_support.single_job_workflow,
      )
      .trim()
      .to_owned()
    let large_blob = @gitops.merge_git(
        dir,
        ["hash-object", "-w", "--stdin"],
        input="name: Unrelated\non: workflow_dispatch\n#" + "x".repeat(66000),
      )
      .trim()
      .to_owned()
    let workflows = @gitops.merge_git(
        dir,
        ["mktree"],
        input="100644 blob \{workflow_blob}\tbuild.yml\n100644 blob \{large_blob}\tunrelated.yml\n",
      )
      .trim()
      .to_owned()
    let github = @gitops.merge_git(
        dir,
        ["mktree"],
        input="040000 tree \{workflows}\tworkflows\n",
      )
      .trim()
      .to_owned()
    let tree = @gitops.merge_git(
        dir,
        ["mktree"],
        input="040000 tree \{github}\t.github\n",
      )
      .trim()
      .to_owned()
    let base = @gitops.merge_git(dir, [
        "commit-tree", tree, "-m", "Target config",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    ignore(merge_check_commit(dir, "feature", base, "feature\n"))
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/build.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, actor, "review repro", "", "feature", "master", false,
    )
    poll_merge_checks(pool, root)
    poll_merge_checks(pool, root)
    let runs = @runtime.list_runs(pool, actor, protocol_repo)
    assert_eq(runs.length(), 1)
    assert_eq(runs[0].workflow_path, ".github/workflows/build.yml")
    let checks = @collaboration.merge_checks(pool, mr)
    assert_eq(checks.length(), 2)
    assert_eq(checks[0].state, "queued")
    assert_true(checks[0].required)
    assert_eq(checks[1].state, "error")
    assert_false(checks[1].required)
    assert_true(checks[1].error.contains("too large"))
    assert_true(checks[1].run_number is None)
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    assert_eq(
      @collaboration.merge_blocker(
        pool,
        scope,
        mr,
        @collaboration.current_comparison(mr),
      ),
      "",
    )
  })
}

///|
async test "reopening observes source before a subsequent push triggers synchronize" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      @collaboration.edit_merge_request(pool, scope, actor, mr, Close(dir))
      let closed = @collaboration.require_merge_request(pool, scope, mr.number)
      ignore(
        @collaboration.activate_merge_request(
          pool,
          scope,
          scope.repo.git_dir(root),
          actor,
          closed,
          closed.edit_version,
          Reopen,
        ),
      )
      // Browser reopen observes refs before redirecting; worker discovery can lag.
      let reopened = @collaboration.refresh_merge_request(
        pool,
        scope,
        dir,
        @collaboration.require_merge_request(pool, scope, mr.number),
      )
      @collaboration.prepare_merge_checks(pool, scope, dir, reopened, actor~)
      ignore(
        merge_check_commit(
          dir,
          "feature",
          @gitops.branch_sha(dir, "feature"),
          "new push after reopen\n",
        ),
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(
        @collaboration.merge_checks(pool, latest).length(),
        1,
        msg="synchronize-only workflow disappeared after push",
      )
    },
    workflow=pull_request_workflow.replace_all(
      old="[opened, reopened, synchronize]",
      new="[synchronize]",
    ),
    required=false,
  )
}

///|
async test "proposed workflow shell and setup changes are pinned before approval and retained on rerun" {
  let proposed = context_workflow
    .replace_all(
      old="      - id: check",
      new="      - id: setup\n        uses: moonhub/setup-moonbit@v1\n        with: {version: nightly}\n      - id: check",
    )
    .replace_all(old="echo fixture", new="moon version --all")
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      assert_eq(
        @collaboration.merge_checks(pool, mr)[0].state,
        "awaiting_approval",
      )
      assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
      let candidate = merge_check_snapshot(
        dir,
        mr,
        @collaboration.current_comparison(mr),
      )
      assert_eq(
        @gitops.merge_git(dir, [
          "show", "-s", "--format=format:%an|%ae|%cn|%ce", candidate,
        ]),
        "Moonhub|merge@moonhub.invalid|Moonhub|merge@moonhub.invalid",
      )
      assert_eq(
        read_workflow_source(dir, candidate, ".github/workflows/build.yml"),
        proposed,
      )
      @collaboration.approve_merge_checks(pool, scope, dir, actor, mr)
      poll_merge_checks(pool, root)
      let run = @runtime.list_runs(pool, actor, protocol_repo)[0]
      assert_eq(run.commit_sha, candidate)
      assert_eq(run.workflow_source, proposed)
      assert_true(
        run.definition.jobs[0].steps[0].kind is SetupMoonBit(v) &&
        v.0 == "nightly",
      )
      assert_true(
        run.definition.jobs[0].steps[1].kind is Run(script) &&
        script.run == "moon version --all",
      )
      assert_eq(
        run.definition.jobs[0].steps[1].settings.literals().get("SHA"),
        Some(candidate),
      )
      let coordinator = merge_check_provider(pool)
      let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
      assert_eq(assignment.version, @protocol.assignment_version)
      assert_eq(assignment.commit_sha, candidate)
      assert_true(assignment.job.steps[0].kind is SetupMoonBit(_))
      assert_true(
        assignment.job.steps[0].kind is SetupMoonBit(v) && v.0 == "nightly",
      )
      assert_true(
        assignment.job.steps[1].kind is Run(script) &&
        script.run == "moon version --all",
      )
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(coordinator.runtime.start(id, token, 1))
      ignore(coordinator.runtime.complete(id, token, completion()))
      let again = rerun_run(pool, root, actor, protocol_repo, run.number)
      assert_eq(again.commit_sha, candidate)
      assert_eq(again.workflow_source, proposed)
      assert_eq(
        ToJson::to_json(again.definition),
        ToJson::to_json(run.definition),
      )
      assert_eq(ToJson::to_json(again.context), ToJson::to_json(run.context))
      finish_merge_check(coordinator)
      let changed = merge_check_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "feature"),
        "next source\n",
        workflows=[
          ("build.yml", proposed.replace_all(old="nightly", new="latest")),
        ],
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(latest.head_sha != mr.head_sha)
      assert_eq(@collaboration.current_comparison(latest).source_sha, changed)
      assert_eq(
        @collaboration.merge_checks(pool, latest)[0].state,
        "awaiting_approval",
      )
      assert_eq(
        @runtime.get_run(pool, actor, protocol_repo, run.number).workflow_source,
        proposed,
      )
      assert_eq(
        @runtime.get_run(pool, actor, protocol_repo, again.number).commit_sha,
        candidate,
      )
      try rerun_run(pool, root, actor, protocol_repo, again.number) catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("historical MR snapshot authorized the new comparison")
      }
    },
    workflow=context_workflow,
    source_workflow=Some(proposed),
    authorize=false,
  )
}

///|
async test "invalid source workflow fails preparation without executing the target definition" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      poll_merge_checks(pool, root)
      let checks = @collaboration.merge_checks(pool, mr)
      assert_eq(checks.length(), 1)
      assert_eq(checks[0].state, "error")
      assert_true(checks[0].error.contains("uses"))
      assert_true(checks[0].run_number is None)
      assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
      assert_false(
        @collaboration.merge_blocker(
          pool,
          scope,
          mr,
          @collaboration.current_comparison(mr),
        ).is_empty(),
      )
    },
    source_workflow=Some(
      @test_support.single_job_workflow.replace_all(
        old="run: echo fixture",
        new="uses: unsupported/action@../invalid",
      ),
    ),
  )
}

///|
async test "deleting a required workflow in the source remains a blocking preparation error" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    ignore(
      merge_check_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "feature"),
        "delete workflow\n",
        workflows=[],
      ),
    )
    poll_merge_checks(pool, root)
    let latest = @collaboration.require_merge_request(pool, scope, mr.number)
    @collaboration.approve_merge_checks(pool, scope, dir, actor, latest)
    poll_merge_checks(pool, root)
    let check = @collaboration.merge_checks(pool, latest)[0]
    assert_true(check.required)
    assert_eq(check.state, "error")
    assert_eq(check.error, "workflow is missing or is not a regular file")
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
    assert_false(
      @collaboration.merge_blocker(
        pool,
        scope,
        latest,
        @collaboration.current_comparison(latest),
      ).is_empty(),
    )
  })
}

///|
async test "candidate discovery includes source additions and excludes optional deletions and changed triggers" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      ignore(
        merge_check_commit(
          dir,
          "feature",
          @gitops.branch_sha(dir, "feature"),
          "add workflow\n",
          workflows=[("added.yml", pull_request_workflow)],
        ),
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      let checks = @collaboration.merge_checks(pool, latest)
      assert_eq(checks.length(), 1)
      assert_eq(checks[0].workflow_path, ".github/workflows/added.yml")
      assert_false(checks[0].required)
      assert_eq(checks[0].state, "awaiting_approval")
      @collaboration.approve_merge_checks(pool, scope, dir, actor, latest)
      poll_merge_checks(pool, root)
      let run = @runtime.list_runs(pool, actor, protocol_repo)[0]
      assert_eq(run.workflow_path, ".github/workflows/added.yml")
      assert_eq(run.workflow_source, pull_request_workflow)
      let coordinator = merge_check_provider(pool)
      finish_merge_check(coordinator)
      ignore(
        merge_check_commit(
          dir,
          "feature",
          @gitops.branch_sha(dir, "feature"),
          "change trigger\n",
          workflows=[("added.yml", @test_support.single_job_workflow)],
        ),
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(@collaboration.merge_checks(pool, latest).is_empty())
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    },
    workflow=pull_request_workflow,
    required=false,
  )
}

///|
async test "simultaneous source and target workflow edits use their merged definition and new comparison" {
  let source_workflow = @test_support.single_job_workflow.replace_all(
    old="echo fixture",
    new="echo proposed",
  )
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      let previous = @runtime.list_runs(pool, actor, protocol_repo)[0]
      let coordinator = merge_check_provider(pool)
      finish_merge_check(coordinator)
      let target = merge_check_commit(
        dir,
        "master",
        @gitops.branch_sha(dir, "master"),
        "MR source\n",
        workflows=[
          (
            "build.yml",
            @test_support.single_job_workflow.replace_all(
              old="name: Protocol fixture",
              new="name: Target updated",
            ),
          ),
        ],
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(latest.target_sha != mr.target_sha)
      assert_eq(latest.head_sha, mr.head_sha)
      let run = @runtime.list_runs(pool, actor, protocol_repo)[0]
      let merged_workflow = source_workflow.replace_all(
        old="name: Protocol fixture",
        new="name: Target updated",
      )
      assert_eq(run.workflow_source, merged_workflow)
      assert_true(run.commit_sha != previous.commit_sha)
      assert_eq(
        read_workflow_source(dir, run.commit_sha, run.workflow_path),
        merged_workflow,
      )
      assert_eq(@collaboration.current_comparison(latest).target_sha, target)
      assert_eq(@collaboration.merge_checks(pool, latest)[0].state, "queued")
      assert_false(
        @collaboration.merge_blocker(
          pool,
          scope,
          latest,
          @collaboration.current_comparison(latest),
        ).is_empty(),
      )
      assert_eq(
        @runtime.get_run(pool, actor, protocol_repo, previous.number).workflow_source,
        source_workflow,
      )
    },
    source_workflow=Some(source_workflow),
  )
}

///|
async test "conflicting candidate workflow edits cannot publish a run" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      ignore(
        merge_check_commit(
          dir,
          "master",
          @gitops.branch_sha(dir, "master"),
          "MR source\n",
          workflows=[
            (
              "build.yml",
              @test_support.single_job_workflow.replace_all(
                old="echo fixture",
                new="echo target",
              ),
            ),
          ],
        ),
      )
      poll_merge_checks(pool, root)
      let latest = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_false(
        @collaboration.current_comparison(latest).block_reason.is_empty(),
      )
      let check = @collaboration.merge_checks(pool, latest)[0]
      assert_eq(check.state, "error")
      assert_true(check.error.contains("conflicts"))
      assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
    },
    source_workflow=Some(
      @test_support.single_job_workflow.replace_all(
        old="echo fixture",
        new="echo source",
      ),
    ),
  )
}

///|
async test "required and source-added automatic workflows share the same pinned candidate across polling" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    ignore(
      merge_check_commit(
        dir,
        "feature",
        @gitops.branch_sha(dir, "feature"),
        "additional workflow\n",
        workflows=[
          ("build.yml", @test_support.single_job_workflow),
          ("extra.yml", pull_request_workflow),
          (
            "invalid.yml",
            pull_request_workflow.replace_all(
              old="run: test -f README.md",
              new="uses: unsupported/action@../invalid",
            ),
          ),
        ],
      ),
    )
    poll_merge_checks(pool, root)
    let latest = @collaboration.require_merge_request(pool, scope, mr.number)
    @collaboration.approve_merge_checks(pool, scope, dir, actor, latest)
    poll_merge_checks(pool, root)
    let runs = @runtime.list_runs(pool, actor, protocol_repo)
    assert_eq(runs.length(), 2)
    assert_eq(runs[0].commit_sha, runs[1].commit_sha)
    for run in runs {
      assert_eq(
        read_workflow_source(dir, run.commit_sha, run.workflow_path),
        run.workflow_source,
      )
      assert_eq(run.context.unwrap().sha, run.commit_sha)
    }
    let checks = @collaboration.merge_checks(pool, latest)
    assert_eq(checks.length(), 3)
    assert_eq(checks[2].state, "error")
    assert_false(checks[2].required)
    assert_true(checks[2].error.contains("uses"))
    poll_merge_checks(pool, root)
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 2)
    assert_eq(
      merge_check_snapshot(
        dir,
        latest,
        @collaboration.current_comparison(latest),
      ),
      runs[0].commit_sha,
    )
  })
}

///|
async test "MR run reruns preserve saved target workflow despite different candidate YAML" {
  let proposed = @test_support.single_job_workflow.replace_all(
    old="echo fixture",
    new="echo proposed",
  )
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      let sha = merge_check_snapshot(
        dir,
        mr,
        @collaboration.current_comparison(mr),
      )
      let inputs = @collaboration.current_comparison(mr)
      assert_true(pin_merge_check_snapshot(dir, mr, inputs, sha))
      assert_true(
        @queries.bind_candidate(
          pool,
          mr.id,
          inputs.source_sha,
          inputs.target_sha,
          mr.target,
          mr.check_generation,
          sha,
        ),
      )
      // Use target YAML with a candidate checkout.
      let legacy = pool.with_transaction(tx => {
        let check_id : Int64 = @db_test.merge_check_id(tx, mr.id)
        insert_run_snapshot(
          tx,
          Initial(
            MergeCheck(
              @runtime.MergeCheckId::new(check_id),
              head=mr.source,
              base=mr.target,
            ),
            {
              repository_id: scope.id,
              actor_id: actor.id,
              workflow_path: ".github/workflows/build.yml",
              workflow_name: "Legacy",
              branch: "feature",
              sha,
              pin: "refs/moonhub/pipelines/mr-\{check_id}",
              source: @test_support.single_job_workflow,
              definition: @workflow.parse(@test_support.single_job_workflow),
              repository: scope.repo.path(),
            },
          ),
        )
      })
      let coordinator = merge_check_provider(pool)
      finish_merge_check(coordinator)
      let again = rerun_run(pool, root, actor, protocol_repo, legacy.number)
      assert_eq(again.commit_sha, sha)
      assert_eq(again.workflow_source, @test_support.single_job_workflow)
      assert_eq(
        ToJson::to_json(again.definition),
        ToJson::to_json(legacy.definition),
      )
      assert_true(again.context is Some({ event_name: "pull_request", .. }))
      assert_eq(read_workflow_source(dir, sha, again.workflow_path), proposed)
      let (assignment, _) = claim_dag_attempt(coordinator, provider_secret)
      assert_eq(assignment.commit_sha, sha)
      assert_true(
        assignment.job.steps[0].kind is Run(script) &&
        script.run == "echo fixture",
      )
    },
    source_workflow=Some(proposed),
  )
}

///|
async test "previous successful MR checks cannot replace current execution approval after restart" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    @db_test.seed_previous_generation_success(pool)
    @database.initialize_db(pool)
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(current.check_generation, mr.check_generation + 1L)
    let revision = @collaboration.current_comparison(current)
    assert_true(
      @collaboration.merge_blocker(pool, scope, current, revision).has_prefix(
        "Required check",
      ),
    )
    poll_merge_checks(pool, root)
    assert_eq(
      @collaboration.merge_checks(pool, current)[0].state,
      "awaiting_approval",
    )
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
    @collaboration.approve_merge_checks(
      pool,
      scope,
      protocol_repo.git_dir(root),
      actor,
      current,
    )
    poll_merge_checks(pool, root)
    let runs = @runtime.list_runs(pool, actor, protocol_repo)
    assert_eq(runs.length(), 1)
    assert_eq(runs[0].definition_version, 10)
  })
}

///|
async test "named required jobs wait for unresolved names that can collide" {
  let workflow =
    #|name: Named checks
    #|on: pull_request
    #|jobs:
    #|  required:
    #|    name: Ship
    #|    runs-on: [self-hosted, linux]
    #|    steps: [{run: echo required}]
    #|  plan:
    #|    runs-on: [self-hosted, linux]
    #|    outputs: {name: '${{ steps.plan.outputs.name }}'}
    #|    steps: [{id: plan, run: echo plan}]
    #|  followup:
    #|    name: '${{ needs.plan.outputs.name }}'
    #|    needs: plan
    #|    runs-on: [self-hosted, linux]
    #|    steps: [{run: echo followup}]
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      @collaboration.save_branch_rule(
        pool,
        scope,
        protocol_repo.git_dir(root),
        actor,
        "master",
        Protect({
          approvals: 0L,
          checks: [
            @collaboration.parse_required_check(
              ".github/workflows/build.yml::job::Ship",
            ),
          ],
          allow_self_approval: false,
          merge_queue: Clear,
        }),
      )
      poll_merge_checks(pool, root)
      let mr = @collaboration.require_merge_request(pool, scope, mr.number)
      let checks = @collaboration.merge_checks(pool, mr)
      assert_eq(checks.length(), 1)
      if checks[0].state == "awaiting_approval" {
        @collaboration.approve_merge_checks(
          pool,
          scope,
          protocol_repo.git_dir(root),
          actor,
          mr,
        )
        poll_merge_checks(pool, root)
      }
      let check = @collaboration.merge_checks(pool, mr)[0]
      assert_eq(check.state, "queued", msg=check.state + ": " + check.error)
      let coordinator = merge_check_provider(pool)
      let (first, first_token) = claim_dag_attempt(coordinator, provider_secret)
      assert_eq(first.job.id, "required")
      ignore(complete_output_job(coordinator, first, first_token, Map([])))
      let revision = @collaboration.current_comparison(mr)
      let waiting = @collaboration.merge_blocker(pool, scope, mr, revision)
      assert_true(waiting.contains("Waiting for job names"), msg=waiting)
      let (plan, plan_token) = claim_dag_attempt(coordinator, provider_secret)
      assert_eq(plan.job.id, "plan")
      ignore(
        complete_output_job(coordinator, plan, plan_token, { "name": "Ship" }),
      )
      let ambiguous = @collaboration.merge_blocker(pool, scope, mr, revision)
      assert_true(
        ambiguous.contains("Required result is ambiguous"),
        msg=ambiguous,
      )
    },
    workflow~,
    required=false,
  )
}

///|
async test "strict checks require the head to contain the latest target even when its candidate is green" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      let target = @gitops.branch_sha(dir, "master")
      let next = @gitops.merge_git(dir, [
          "commit-tree",
          target + "^{tree}",
          "-p",
          target,
          "-m",
          "advance",
        ])
        .trim()
        .to_owned()
      ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", next]))
      poll_merge_checks(pool, root)
      finish_merge_check(merge_check_provider(pool))
      let (updated, checks, readiness) = @collaboration.observe_merge_checks(
        pool,
        actor,
        scope,
        mr.number,
      )
      assert_eq(updated.head_sha, mr.head_sha)
      assert_eq(updated.target_sha, Some(next))
      assert_eq(checks[0].conclusion, "success")
      assert_true(readiness is Blocked(code="branch_update_required", ..))
    },
    check_policy="strict",
  )
}

///|
async test "loose checks only accept the exact push when no pull request workflow applies" {
  for
    (pr_trigger, branch) in [
      (false, "feature"),
      (true, "feature"),
      (false, "other"),
    ] {
    let workflow = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new=if pr_trigger { "on: [push, pull_request]" } else { "on: push" },
    )
    with_merge_check_fixture(
      (pool, root, scope, actor, mr) => {
        let dir = protocol_repo.git_dir(root)
        @repository.set_pipeline_push_enabled(
          pool, root, actor, protocol_repo, true,
        )
        let feature = @gitops.branch_sha(dir, "feature")
        let (old, head) = if branch == "feature" {
          (feature, merge_check_commit(dir, branch, feature, "next head\n"))
        } else {
          // The push has identical commit and workflow bytes but a different ref.
          ignore(
            @gitops.merge_git(dir, ["update-ref", "refs/heads/other", feature]),
          )
          ("0".repeat(40), feature)
        }
        for phase in ["prepared", "committed"] {
          @repository.record_received_transaction(
            pool,
            actor,
            protocol_repo,
            "d".repeat(32),
            phase,
            "\{old} \{head} refs/heads/\{branch}",
          )
        }
        assert_true(run_next_ref_event(pool, root))
        let coordinator = merge_check_provider(pool)
        finish_merge_check(coordinator)
        poll_merge_checks(pool, root)
        if pr_trigger {
          finish_merge_check(coordinator, result="failure")
        }
        let (current, checks, readiness) = @collaboration.observe_merge_checks(
          pool,
          actor,
          scope,
          mr.number,
        )
        if branch != "feature" {
          assert_eq(current.head_sha, Some(head))
          assert_false(readiness is Ready)
          assert_true(checks[0].conclusion != "success")
        } else if pr_trigger {
          assert_eq(checks[0].candidate_sha, current.test_merge_sha)
          assert_eq(checks[0].conclusion, "failure")
          assert_true(readiness is Blocked(code="checks_failed", ..))
        } else {
          assert_eq(checks[0].candidate_sha, current.head_sha)
          assert_eq(checks[0].conclusion, "success")
          assert_true(readiness is Ready)
          async fn summary() -> String {
            @collaboration.merge_list_metadata(pool, scope, [current])[current.id].checks
          }
          assert_eq(summary(), "success")
          let run = checks[0].run_number.unwrap()
          ignore(rerun_run(pool, root, actor, protocol_repo, run))
          assert_eq(summary(), "pending")
          finish_merge_check(coordinator, result="failure")
          assert_eq(summary(), "failure")
          assert_eq(
            @collaboration.merge_checks(pool, current)[0].conclusion,
            "failure",
          )
          ignore(rerun_run(pool, root, actor, protocol_repo, run))
          finish_merge_check(coordinator)
          assert_eq(summary(), "success")
          let target = current.target_sha.unwrap()
          ignore(
            @test_support.merge_test_commit(
              dir,
              "master",
              target,
              "advance target",
              preserve_files=true,
            ),
          )
          let advanced = @collaboration.refresh_merge_request(
            pool, scope, dir, current,
          )
          for _ in 0..<2 {
            pool.with_transaction(tx => {
              assert_true(@queries.obsolete_checks(tx, current.id).is_empty())
            })
            assert_eq(
              @collaboration.merge_checks(pool, current)[0].conclusion,
              "success",
            )
          }
          assert_true(advanced.target_sha != current.target_sha)
          let newer = merge_check_commit(dir, branch, head, "yet another push")
          record_merge_check_ref_update(pool, actor, branch, head, newer)
          assert_eq(summary(), "")
        }
        assert_eq(
          @collaboration.merge_check_history(pool, scope, current).length(),
          if branch == "feature" && !pr_trigger {
            3
          } else {
            1
          },
        )
      },
      workflow~,
      check_policy="loose",
    )
  }
}

///|
async test "invalid attachments leave the original target, green check and candidate refs intact" {
  with_merge_check_fixture((pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(queue_test_commit(dir, "release", base, "release.txt", "release"))
    poll_merge_checks(pool, root)
    finish_merge_check(merge_check_provider(pool))
    let observed = @collaboration.require_merge_request(pool, scope, mr.number)
    let candidate = observed.test_merge_sha.unwrap()
    let pin = "refs/pull/1/merge"
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", pin]).trim().to_owned(),
      candidate,
    )
    try
      @collaboration.update_merge_request(
        pool,
        scope,
        dir,
        actor,
        observed,
        "Update",
        "[file](/alice/demo/attachments/invalid)",
        "release",
        observed.edit_version,
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_eq(message, "invalid attachment URL")
      err => raise err
    } noraise {
      _ => fail("invalid attachment accepted")
    }
    let after = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(after.target_sha, Some(base))
    assert_eq(after.test_merge_sha, Some(candidate))
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", "refs/moonhub/current/1/target"])
      .trim()
      .to_owned(),
      base,
    )
    assert_eq(@gitops.read_pull_refs(dir, mr.number).merge, candidate)
    assert_eq(@collaboration.merge_checks(pool, after)[0].conclusion, "success")
  })
}

///|
async test "a discovered candidate is archived only on first check binding, including a retry after pinning" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      poll_merge_checks(pool, root)
      let current = @collaboration.require_merge_request(pool, scope, mr.number)
      let candidate = current.test_merge_sha.unwrap()
      let archive_ref = "refs/moonhub/archive/" + candidate
      assert_eq(
        @gitops.merge_git_command(dir, [
          "rev-parse", "--verify", "--quiet", archive_ref,
        ]).0,
        1,
      )
      // A workflow discovered later within this very generation must
      // not inherit the unarchived discovery-only test_merge_sha.
      @collaboration.prepare_merge_checks(pool, scope, dir, current, workflows=[
        ".github/workflows/build.yml",
      ])
      assert_true(@queries.needs_archive(pool, mr.id, current.check_generation))
      @collaboration.save_branch_rule(
        pool,
        scope,
        dir,
        actor,
        "master",
        Protect({
          approvals: 0L,
          checks: [
            @collaboration.parse_required_check(".github/workflows/build.yml"),
          ],
          allow_self_approval: false,
          merge_queue: Clear,
        }),
      )
      let current = @collaboration.require_merge_request(pool, scope, mr.number)
      @collaboration.prepare_merge_checks(pool, scope, dir, current, actor~)
      assert_true(@queries.needs_archive(pool, mr.id, current.check_generation))
      assert_true(
        @collaboration.merge_checks(pool, current)[0].candidate_sha is None,
      )
      // Simulate a stop between the ref transaction and the database binding.
      @gitops.archive_check(
        dir,
        mr.number,
        @collaboration.current_comparison(current),
        candidate~,
      )
      assert_eq(
        @gitops.merge_git(dir, ["rev-parse", archive_ref]).trim().to_owned(),
        candidate,
      )
      poll_merge_checks(pool, root)
      assert_false(
        @queries.needs_archive(pool, mr.id, current.check_generation),
      )
      assert_eq(
        @collaboration.merge_checks(pool, current)[0].candidate_sha,
        Some(candidate),
      )
      ignore(
        @db_test.seed_pending_check(
          pool,
          mr.id,
          mr.range_activity_id,
          current.check_generation,
          ".github/workflows/later.yml",
          "awaiting_approval",
        ),
      )
      assert_false(
        @queries.needs_archive(pool, mr.id, current.check_generation),
      )
      poll_merge_checks(pool, root)
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    },
    required=false,
  )
}

///|
async test "conflicted checks retain target-only advances before a candidate exists" {
  with_merge_check_fixture(required=false, (pool, root, scope, actor, mr) => {
    let dir = protocol_repo.git_dir(root)
    let base = mr.target_sha.unwrap()
    let target = merge_check_commit(dir, "master", base, "conflicting target\n")
    let current = @collaboration.refresh_merge_request(pool, scope, dir, mr)
    assert_eq(current.range_activity_id, mr.range_activity_id)
    assert_false(current.block_reason.is_empty())
    let pin = "refs/moonhub/archive/" + target
    assert_eq(
      @gitops.merge_git_command(dir, ["rev-parse", "--verify", "--quiet", pin]).0,
      1,
    )
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/build.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    // A failed Git transaction cannot leave a durable, unpinned check.
    ignore(@gitops.merge_git(dir, ["update-ref", pin, base]))
    try
      @collaboration.approve_merge_checks(pool, scope, dir, actor, current)
    catch {
      @gitops.Failure(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted an unexpected archive ref")
    }
    assert_true(@collaboration.merge_checks(pool, current).is_empty())
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", pin, base]))
    @collaboration.approve_merge_checks(pool, scope, dir, actor, current)
    assert_eq(
      @gitops.merge_git(dir, ["rev-parse", pin]).trim().to_owned(),
      target,
    )
    poll_merge_checks(pool, root)
    let check = @collaboration.merge_checks(pool, current)[0]
    assert_eq(check.state, "error")
    assert_true(check.candidate_sha is None)
    @collaboration.save_branch_rule(pool, scope, dir, actor, "master", Remove)
    let current = @collaboration.require_merge_request(pool, scope, mr.number)
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/master", base, target]),
    )
    ignore(@collaboration.refresh_merge_request(pool, scope, dir, current))
    ignore(
      @gitops.merge_git(dir, ["reflog", "expire", "--expire=now", "--all"]),
    )
    ignore(@gitops.merge_git(dir, ["gc", "--prune=now"]))
    assert_eq(
      @gitops.merge_git(dir, ["cat-file", "-t", target]).trim().to_owned(),
      "commit",
    )
    assert_eq(
      @repository.reconcile_pull_archive(pool, root, protocol_repo, apply=false),
      (0, 0),
    )
  })
}
