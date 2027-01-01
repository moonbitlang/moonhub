///|
fn observed_range(
  mr : @collaboration.MergeRequest,
) -> @collaboration.ObservedReviewRange {
  {
    head_sha: mr.head_sha.unwrap(),
    target: mr.target,
    merge_base_sha: mr.merge_base_sha.unwrap(),
    check_generation: mr.check_generation,
  }
}

///|
fn observed_merge(
  mr : @collaboration.MergeRequest,
) -> @collaboration.ObservedMerge {
  { range: observed_range(mr), edit_version: mr.edit_version, }
}

///|
let merge_group_workflow : String =
  #|name: Merge candidate
  #|on:
  #|  merge_group:
  #|    types: [checks_requested]
  #|    branches: [master]
  #|jobs:
  #|  test:
  #|    name: Required tests
  #|    runs-on: [self-hosted, linux]
  #|    env:
  #|      BASE_SHA: ${{ github.event.merge_group.base_sha }}
  #|      HEAD_SHA: ${{ github.event.merge_group.head_sha }}
  #|      EVENT_PATH: ${{ github.event_path }}
  #|    steps:
  #|      - uses: actions/checkout@v4
  #|      - run: test "$(git rev-parse HEAD)" = "$HEAD_SHA"

///|
async fn queue_test_commit(
  dir : String,
  branch : String,
  base : String,
  file : String,
  content : String,
  author~ : @gitops.GitIdentity = @gitops.system_git_identity,
) -> String {
  let entries = @gitops.merge_git(dir, ["ls-tree", base])
  let blob = @gitops.merge_git(
      dir,
      ["hash-object", "-w", "--stdin"],
      input=content,
    )
    .trim()
    .to_owned()
  let tree = @gitops.merge_git(
      dir,
      ["mktree"],
      input=entries + "100644 blob \{blob}\t\{file}\n",
    )
    .trim()
    .to_owned()
  let sha = @gitops.create_commit(
    dir,
    tree~,
    parents=[base],
    message="Add " + file + "\n",
    author~,
    committer=@gitops.system_git_identity,
    failure_message="fixture",
  )
  ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/" + branch, sha]))
  sha
}

///|
async fn poll_queue_fixture(pool : @database.Database, root : String) -> Unit {
  {
    ignore(@db_test.poll_queue_now(pool))
    ignore(@db_test.retry_group_now(pool))
  }
  ignore(@collaboration.run_next_merge_queue(pool, root))
  ignore(run_next_merge_group_workflow(pool, root))
}

///|
async fn with_queue_fixture(
  policy : @collaboration.MergeQueuePolicy,
  dependent~ : Bool = false,
  require_checks~ : Bool = true,
  reviewed_deletion~ : Bool = false,
  dismiss_stale_approvals~ : Bool = true,
  check_policy~ : String = "candidate",
  advance_leader~ : Bool = false,
  verify : async (
    @database.Database,
    String,
    @repository.RepositoryScope,
    @domain.CurrentUser,
    @collaboration.MergeRequest,
    @collaboration.MergeRequest,
    String,
  ) -> Unit,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, protocol_repo)
    let dir = protocol_repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, merge_group_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let first_parent = if advance_leader {
      queue_test_commit(
        dir, "external", base, "external.txt", "included by first",
      )
    } else {
      base
    }
    let first_sha = queue_test_commit(
      dir,
      "first",
      first_parent,
      "first.txt",
      "first\n",
      author={ name: "Ann", email: "7+ann@users.noreply.moonhub.invalid", },
    )
    ignore(
      queue_test_commit(
        dir,
        "second",
        if dependent {
          first_sha
        } else {
          base
        },
        "second.txt",
        "second\n",
        author={ name: "Bo", email: "8+bo@users.noreply.moonhub.invalid", },
      ),
    )
    let admin = @identity.active_user_by_name(pool, "admin")
    if reviewed_deletion {
      // The second tree only adds second.txt relative to master. Once first
      // is an ancestor of the target, the same head also deletes first.txt.
      let tree = @gitops.merge_git(dir, ["rev-parse", "second^{tree}"])
        .trim()
        .to_owned()
      let source = @gitops.create_commit(
        dir,
        tree~,
        parents=[first_sha],
        message="only second",
        author=@gitops.system_git_identity,
        committer=@gitops.system_git_identity,
        failure_message="fixture",
      )
      ignore(
        @gitops.merge_git(dir, ["update-ref", "refs/heads/second", source]),
      )
    }
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: if reviewed_deletion {
          1L
        } else {
          0L
        },
        checks: if require_checks {
          [
            @collaboration.parse_required_check(
              ".github/workflows/build.yml::job::Required tests",
            ),
          ]
        } else {
          []
        },
        allow_self_approval: false,
        merge_queue: Set(policy),
      }),
      check_policy~,
      dismiss_stale_approvals~,
    )
    let first = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "First",
      "",
      "first",
      "master",
      false,
      authorize_checks=true,
    )
    let second = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Second",
      "",
      "second",
      "master",
      false,
      authorize_checks=true,
    )
    while run_next_merge_check(pool, root) {

    }
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 0)
    if reviewed_deletion {
      @collaboration.submit_merge_review(
        pool,
        scope,
        dir,
        admin,
        first.number,
        observed_range(first),
        Approve(""),
      )
      @collaboration.submit_merge_review(
        pool,
        scope,
        dir,
        admin,
        second.number,
        observed_range(second),
        Approve(""),
      )
    }
    @collaboration.enqueue_merge(
      pool,
      scope,
      dir,
      actor,
      first.number,
      observed_merge(first),
    )
    @collaboration.enqueue_merge(
      pool,
      scope,
      dir,
      admin,
      second.number,
      observed_merge(second),
    )
    verify(pool, root, scope, actor, first, second, base)
  }) catch {
    @domain.BadRequest(message~) => fail(message)
    err => raise err
  }
}

///|
async test "merge queue verifies speculative heads and rebuilds after a failed predecessor" {
  with_queue_fixture(@collaboration.MergeQueuePolicy::default(), (
    pool,
    root,
    scope,
    actor,
    first,
    second,
    base,
  ) => {
    let dir = protocol_repo.git_dir(root)
    assert_false(@collaboration.run_next_merge_job(pool, root))
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let groups = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(groups.length(), 2)
    assert_eq(groups[0].number.0, first.number)
    assert_eq(groups[1].number.0, second.number)
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    let build = @runtime.get_run(
      pool,
      actor,
      protocol_repo,
      groups[1].run_numbers[0],
    )
    let context = build.context.unwrap()
    assert_eq(context.event_name, "merge_group")
    assert_eq(context.sha, groups[1].candidate_sha)
    assert_eq(
      build.definition.jobs[0].steps[1].settings.literals().get("BASE_SHA"),
      Some(base),
    )
    assert_eq(
      build.definition.jobs[0].steps[1].settings.literals().get("HEAD_SHA"),
      Some(context.sha),
    )
    let provider = @identity.random_hex(32)
    let coordinator = test_services(pool)
    ignore(
      coordinator.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "queue-provider",
        provider,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    let (assignment, token) = claim_dag_attempt(coordinator, provider)
    assert_eq(assignment.job.context.event_name, Some("merge_group"))
    let assigned_run = @runtime.get_run(
      pool,
      actor,
      protocol_repo,
      @runtime.RunNumber::new(
        @protocol.parse_decimal(assignment.run_id).unwrap(),
      ),
    )
    let assigned_context = assigned_run.context.unwrap()
    let event_ref = match assigned_context.event.unwrap().get("ref") {
      Some(String(value)) => value
      _ => fail("merge group event has no ref")
    }
    assert_eq(assigned_context.event_name, "merge_group")
    assert_true(
      assigned_context.event.unwrap().get("merge_group")
      is Some({ "head_sha": String(assigned_sha), .. }) &&
      assigned_sha == assigned_context.sha,
    )
    assert_eq(assignment.job.context.reference, Some(event_ref))
    assert_eq(
      assignment.job.event.get("action"),
      Some(Json::string("checks_requested")),
    )
    assert_eq(
      assignment.job.event.get("merge_group"),
      assigned_context.event.unwrap().get("merge_group"),
    )
    assert_eq(assignment.job.context.dispatch_context, Some("true"))
    assert_eq(assignment.version, @protocol.assignment_version)
    assert_eq(assignment.job.context.reference, Some(event_ref))
    assert_eq(
      assignment.job.event.get("ref"),
      assigned_context.event.unwrap().get("ref"),
    )
    assert_eq(assignment.job.context.run_attempt, Some("1"))
    assert_true(assignment.job.event.get("repository") is Some(Object(_)))
    assert_eq(
      assignment.job.event.get("merge_group"),
      assigned_context.event.unwrap().get("merge_group"),
    )
    let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(coordinator.runtime.start(attempt, token, 1))
    ignore(
      coordinator.runtime.complete(
        attempt,
        token,
        completion(conclusion="failure"),
      ),
    )
    assert_true(
      assigned_context.event.unwrap().get("merge_group")
      is Some(
        {
          "base_ref": String("refs/heads/master"),
          "base_sha": String(event_base),
          "head_ref": String(head_ref),
          "head_sha": String(head_sha),
          ..
        },
      ) &&
      event_base == base &&
      head_ref.has_prefix("refs/heads/gh-readonly-queue/master/") &&
      head_sha == assigned_context.sha,
    )
    assert_eq(
      @gitops.merge_git(dir, ["show", context.sha + ":first.txt"]),
      "first\n",
    )
    assert_eq(
      @gitops.merge_git(dir, ["show", context.sha + ":second.txt"]),
      "second\n",
    )
    poll_queue_fixture(pool, root)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, first.number).job_status,
      "failed",
    )
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, build.number).state
      is Completed(Cancelled),
    )
    poll_queue_fixture(pool, root)
    let rebuilt = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(rebuilt.length(), 1)
    assert_eq(rebuilt[0].number.0, second.number)
    assert_true(rebuilt[0].candidate_sha != groups[1].candidate_sha)
    let checked = rebuilt[0].candidate_sha
    let (rebuilt_assignment, rebuilt_token) = claim_dag_attempt(
      coordinator, provider,
    )
    let rebuilt_attempt = @runtime.parse_attempt_id(
      rebuilt_assignment.attempt_id,
    )
    ignore(coordinator.runtime.start(rebuilt_attempt, rebuilt_token, 1))
    ignore(
      coordinator.runtime.complete(rebuilt_attempt, rebuilt_token, completion()),
    )
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), checked)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, second.number).merged_sha,
      checked,
    )
    assert_eq(
      @gitops.merge_git_command(dir, ["cat-file", "-e", checked + ":first.txt"]).0,
      128,
    )
    for _ in 0..<3 {
      poll_queue_fixture(pool, root)
    }
    assert_eq(
      @gitops.merge_git(dir, ["for-each-ref", "refs/heads/gh-readonly-queue/"]),
      "",
    )
  })
}

///|
async fn assert_queue_attribution(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  first : @collaboration.MergeRequest,
  second : @collaboration.MergeRequest,
  first_sha : String,
  tip : String,
) -> Unit {
  for (mr, id, sha) in [(first, 1L, first_sha), (second, 3L, tip)] {
    let merged = @collaboration.require_merge_request(pool, scope, mr.number)
    assert_eq(merged.status, "merged")
    assert_eq(merged.merged_sha, sha)
    assert_eq(merged.merged_by.unwrap().id.0, id)
    let events = @collaboration.list_merge_activity(pool, merged, 1L).filter(event => {
      event.kind == "merged"
    })
    assert_eq(events.length(), 1)
    assert_eq(events[0].actor_id.unwrap().0, id)
    assert_eq(events[0].body, sha)
  }
}

///|
async test "merge queue publishes passing batches at their tested tip" {
  let policy = {
    ..@collaboration.MergeQueuePolicy::default(),
    minimum_batch: @v1.Count::new(2L),
    maximum_batch: @v1.Count::new(2L),
    merge_method: "squash",
  }
  with_queue_fixture(policy, check_policy="strict", (
    pool,
    root,
    scope,
    actor,
    first,
    second,
    base,
  ) => {
    let dir = protocol_repo.git_dir(root)
    ignore(@gitops.run_git(dir, ["replace", first.head_sha.unwrap(), base]))
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let groups = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=format:%an|%ae|%cn|%ce",
        groups[1].candidate_sha,
      ]),
      "alice|1+alice@users.noreply.moonhub.invalid|admin|3+admin@users.noreply.moonhub.invalid",
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=format:%cn",
        groups[0].candidate_sha,
      ]),
      "alice",
    )
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    finish_merge_check(coordinator)
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), groups[1].candidate_sha)
    assert_eq(
      @gitops.run_git(dir, ["show", "master:first.txt"], object_mode=RawObjects),
      "first\n",
    )
    assert_queue_attribution(
      pool,
      scope,
      first,
      second,
      groups[0].candidate_sha,
      groups[1].candidate_sha,
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=%P",
        groups[1].candidate_sha,
      ])
      .trim()
      .to_owned(),
      groups[0].candidate_sha,
    )
  })
}

///|
async test "merge queue rebase can batch a failing predecessor with a passing combined candidate" {
  let policy = {
    ..@collaboration.MergeQueuePolicy::default(),
    merge_method: "rebase",
    maximum_batch: @v1.Count::new(2L),
    only_passing: false,
  }
  with_queue_fixture(policy, (pool, root, scope, actor, first, second, base) => {
    let dir = protocol_repo.git_dir(root)
    ignore(@gitops.run_git(dir, ["replace", first.head_sha.unwrap(), base]))
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let groups = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(groups.length(), 2)
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator, result="failure")
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    finish_merge_check(coordinator)
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), groups[1].candidate_sha)
    assert_eq(
      @gitops.run_git(dir, ["show", "master:first.txt"], object_mode=RawObjects),
      "first\n",
    )
    assert_queue_attribution(
      pool,
      scope,
      first,
      second,
      groups[0].candidate_sha,
      groups[1].candidate_sha,
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=%P",
        groups[0].candidate_sha,
      ])
      .trim()
      .to_owned(),
      base,
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=%P",
        groups[1].candidate_sha,
      ])
      .trim()
      .to_owned(),
      groups[0].candidate_sha,
    )
    let rows = @db_test.merge_ref_events(pool)
    assert_eq(rows.length(), 1)
    assert_eq((rows[0].old_sha : String), base)
    assert_eq((rows[0].new_sha : String), groups[1].candidate_sha)
    assert_eq(@db_test.merge_group_event_count(pool), 2)
  })
}

///|
async test "jumping and removing a queue entry invalidates old builds and deadlines evict the leader" {
  with_queue_fixture(@collaboration.MergeQueuePolicy::default(), (
    pool,
    root,
    scope,
    actor,
    first,
    second,
    base,
  ) => {
    let dir = protocol_repo.git_dir(root)
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let groups = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    @collaboration.dequeue_merge(
      pool,
      scope,
      dir,
      actor,
      second.number,
      groups[1].id.0,
    )
    @collaboration.enqueue_merge(
      pool,
      scope,
      dir,
      actor,
      second.number,
      observed_merge(second),
      jump_queue=true,
    )
    let reordered = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(reordered.map(item => item.number.0), [
      second.number,
      first.number,
    ])
    assert_true(reordered.all(item => item.candidate_sha.is_empty()))
    try
      @collaboration.dequeue_merge(
        pool,
        scope,
        dir,
        actor,
        second.number,
        groups[1].id.0,
      )
    catch {
      @domain.StaleVersion(_) => ()
      err => raise err
    } noraise {
      _ => fail("an old queue entry removed the requeued pull request")
    }
    poll_queue_fixture(pool, root)
    let active = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_false(active[0].candidate_sha.is_empty())
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=format:%an|%cn",
        groups[1].candidate_sha,
      ]),
      "admin|admin",
    )
    assert_eq(
      @gitops.merge_git(dir, [
        "show",
        "-s",
        "--format=format:%an|%cn",
        active[0].candidate_sha,
      ]),
      "alice|alice",
    )
    ignore(@db_test.expire_queue_group(pool, active[0].id))
    finish_merge_check(merge_check_provider(pool))
    poll_queue_fixture(pool, root)
    let removed = @collaboration.require_merge_request(
      pool,
      scope,
      second.number,
    )
    assert_eq(removed.job_status, "failed")
    assert_eq(removed.job_error, "Merge group required checks timed out.")
    assert_eq(@gitops.branch_sha(dir, "master"), base)
  })
}

///|
async test "merge queue recovers a published batch once after an interrupted database finish" {
  let policy = {
    ..@collaboration.MergeQueuePolicy::default(),
    maximum_batch: @v1.Count::new(2L),
  }
  with_queue_fixture(policy, check_policy="strict", (
    pool,
    root,
    scope,
    actor,
    first,
    second,
    base,
  ) => {
    let dir = protocol_repo.git_dir(root)
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let candidates = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    let tip = candidates[1].candidate_sha
    pool.with_transaction(tx => {
      for position, mr in [first, second] {
        let candidate = candidates[position]
        ignore(
          @db_test.start_merge_in_transaction(
            tx,
            candidate.candidate_sha,
            mr.id,
          ),
        )
        ignore(
          @db_test.set_batch_base(
            tx,
            base,
            candidate.id,
            position.to_int64(),
            position == 1,
            candidate.id,
          ),
        )
      }
      ignore(@db_test.seed_push_webhook(tx, scope.id, actor.id))
    })
    let first_sha = candidates[0].candidate_sha
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--stdin"],
        input="start\nupdate refs/heads/master \{tip} \{base}\ncreate refs/moonhub/merges/\{first.id} \{first_sha}\ncreate refs/moonhub/merges/\{second.id} \{tip}\nprepare\ncommit\n",
      ),
    )
    // A later push must keep its position even if the batch is recorded last.
    let advanced = queue_test_commit(dir, "master", tip, "later.txt", "later\n")
    let key = @identity.random_hex(16)
    for phase in ["prepared", "committed"] {
      @repository.record_received_transaction(
        pool,
        actor,
        protocol_repo,
        key,
        phase,
        "\{tip} \{advanced} refs/heads/master\n",
      )
    }
    ignore(@db_test.disable_site_admin(pool))
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    assert_queue_attribution(pool, scope, first, second, first_sha, tip)
    for mr in [first, second] {
      let merged = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(
        @gitops.merge_git(dir, ["rev-parse", "refs/moonhub/merges/\{mr.id}"])
        .trim()
        .to_owned(),
        merged.merged_sha,
      )
    }
    assert_eq(@gitops.branch_sha(dir, "master"), advanced)
    assert_eq(@db_test.ref_events(pool, scope.id).map(e => e.commit_sha), [
      advanced, tip,
    ])
    let events = @db_test.merge_push_payloads(pool)
    assert_eq(events.length(), 1)
    assert_true(
      @json.parse((events[0].payload : String))
      is { "before": String(previous), "after": String(next), .. } &&
      previous == base &&
      next == tip,
    )
    assert_eq(@db_test.merge_ref_event_count(pool), 1)
  })
}

///|
async test "a changed queued source drops its old checks before rebuild" {
  with_queue_fixture(@collaboration.MergeQueuePolicy::default(), (
    pool,
    root,
    scope,
    actor,
    first,
    second,
    base,
  ) => {
    let dir = protocol_repo.git_dir(root)
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let before = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    let new_source = queue_test_commit(
      dir,
      first.source,
      @gitops.branch_sha(dir, first.source),
      "changed.txt",
      "changed\n",
    )
    assert_true(new_source != before[0].candidate_sha)
    poll_queue_fixture(pool, root)
    let invalidated = @collaboration.require_merge_request(
      pool,
      scope,
      first.number,
    )
    assert_eq(invalidated.job_status, "failed")
    assert_true(invalidated.job_error.contains("source branch changed"))
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, before[1].run_numbers[0]).state
      is Completed(Cancelled),
    )
    poll_queue_fixture(pool, root)
    let after = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(after.map(item => item.number.0), [second.number])
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    assert_true(after[0].candidate_sha != before[1].candidate_sha)
  })
}

///|
async test "dependent squash uses fixed sources before and after a partial queue publication" {
  for speculative in [false, true] {
    let policy = {
      ..@collaboration.MergeQueuePolicy::default(),
      merge_method: "squash",
    }
    with_queue_fixture(policy, dependent=true, (
      pool,
      root,
      scope,
      actor,
      first,
      second,
      _,
    ) => {
      let dir = protocol_repo.git_dir(root)
      poll_queue_fixture(pool, root)
      if speculative {
        poll_queue_fixture(pool, root)
      }
      let before = @collaboration.merge_queue_items(
        pool,
        scope,
        Some(actor),
        "master",
      )
      let coordinator = merge_check_provider(pool)
      finish_merge_check(coordinator)
      poll_queue_fixture(pool, root)
      let first_sha = @collaboration.require_merge_request(
          pool,
          scope,
          first.number,
        ).merged_sha
      assert_eq(@gitops.branch_sha(dir, "master"), first_sha)
      ignore(
        @gitops.merge_git(dir, [
          "update-ref",
          "refs/heads/first",
          @gitops.branch_sha(dir, "second"),
        ]),
      )
      poll_queue_fixture(pool, root)
      let after = @collaboration.merge_queue_items(
        pool,
        scope,
        Some(actor),
        "master",
      )
      assert_eq(after.length(), 1)
      let sha = after[0].candidate_sha
      if speculative {
        assert_eq(sha, before[1].candidate_sha)
      }
      assert_eq(
        @gitops.merge_git(dir, [
          "show", "-s", "--format=format:%(trailers)", first_sha,
        ]),
        "Co-authored-by: Ann <7+ann@users.noreply.moonhub.invalid>\n",
      )
      assert_eq(
        @gitops.merge_git(dir, [
          "show", "-s", "--format=format:%(trailers)", sha,
        ]),
        "Co-authored-by: Bo <8+bo@users.noreply.moonhub.invalid>\n",
      )
      finish_merge_check(coordinator)
      poll_queue_fixture(pool, root)
      assert_eq(
        @collaboration.require_merge_request(pool, scope, second.number).merged_sha,
        sha,
      )
    })
  }
}

///|
async test "a revoked follower cancels a ready merge batch and can be requeued by another operator" {
  let policy = {
    ..@collaboration.MergeQueuePolicy::default(),
    maximum_batch: @v1.Count::new(2L),
  }
  with_queue_fixture(policy, (pool, root, scope, actor, first, second, base) => {
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    finish_merge_check(coordinator)
    ignore(@db_test.disable_site_admin(pool))
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(protocol_repo.git_dir(root), "master"), base)
    let remaining = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(remaining.map(item => item.number.0), [first.number])
    assert_false(remaining[0].candidate_sha.is_empty())
    let failed = @collaboration.require_merge_request(
      pool,
      scope,
      second.number,
    )
    assert_eq(failed.job_status, "failed")
    @collaboration.enqueue_merge(
      pool,
      scope,
      protocol_repo.git_dir(root),
      actor,
      failed.number,
      observed_merge(failed),
    )
    let requeued = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(requeued.map(item => item.number.0), [first.number, second.number])
    assert_true(requeued[1].candidate_sha.is_empty())
  })
}

///|
async test "merge queue and merge group workflow workers batch-merge promptly without idle sleeps" {
  let policy : @collaboration.MergeQueuePolicy = {
    ..@collaboration.MergeQueuePolicy::default(),
    build_concurrency: @v1.Count::new(4L),
    minimum_batch: @v1.Count::new(2L),
    maximum_batch: @v1.Count::new(2L),
  }
  with_queue_fixture(policy, require_checks=false, (
    pool,
    root,
    scope,
    _,
    first,
    second,
    _,
  ) => {
    @async.with_task_group(group => {
      // Use a long idle wait so any missed wakeup deterministically times out,
      // while normal prompt handoffs have ample headroom for parallel CI load.
      @collaboration.start_merge_worker(
        pool,
        root,
        group,
        on_queue_group=wake_ref_event_worker,
        idle_wait_ms=10_000,
      )
      start_ref_event_worker(pool, root, group, idle_wait_ms=10_000)
      @async.with_timeout(5_000, () => {
        for ;; {
          if @collaboration.require_merge_request(pool, scope, first.number).status ==
            "merged" &&
            @collaboration.require_merge_request(pool, scope, second.number).status ==
            "merged" {
            break
          }
          @async.sleep(15)
        }
      })
    })
  })
}

///|
async test "merge queue replaces successful speculative groups after an external target fast forward" {
  let policy = {
    ..@collaboration.MergeQueuePolicy::default(),
    minimum_batch: @v1.Count::new(2L),
    maximum_batch: @v1.Count::new(2L),
  }
  with_queue_fixture(policy, (pool, root, scope, actor, first, second, base) => {
    let dir = protocol_repo.git_dir(root)
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let original = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    finish_merge_check(coordinator)
    let advanced = queue_test_commit(
      dir, "master", base, "external.txt", "keep this\n",
    )
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), advanced)
    let rebuilt = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    assert_eq(rebuilt.map(group => group.number.0), [
      first.number,
      second.number,
    ])
    for i, group in rebuilt {
      assert_true(group.candidate_sha != original[i].candidate_sha)
      assert_true(group.run_numbers[0] != original[i].run_numbers[0])
      let parent = if i == 0 { advanced } else { rebuilt[i - 1].candidate_sha }
      assert_eq(
        @gitops.merge_git(dir, ["rev-parse", group.candidate_sha + "^1"])
        .trim()
        .to_owned(),
        parent,
      )
    }
    finish_merge_check(coordinator)
    finish_merge_check(coordinator)
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), rebuilt[1].candidate_sha)
    assert_eq(
      @gitops.merge_git(dir, ["show", "master:external.txt"]),
      "keep this\n",
    )
    assert_eq(@db_test.merge_ref_event_count(pool), 1)
  })
}

///|
async test "strict queue removes stale sources after green builds and accepts an updated source" {
  let policy = {
    ..@collaboration.MergeQueuePolicy::default(),
    minimum_batch: @v1.Count::new(2L),
    maximum_batch: @v1.Count::new(2L),
  }
  with_queue_fixture(policy, check_policy="strict", (
    pool,
    root,
    scope,
    actor,
    first,
    second,
    base,
  ) => {
    let dir = protocol_repo.git_dir(root)
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    finish_merge_check(coordinator)
    let advanced = queue_test_commit(
      dir, "master", base, "external.txt", "keep this\n",
    )
    for mr in [first, second] {
      poll_queue_fixture(pool, root)
      let removed = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(removed.job_status, "failed")
      assert_true(removed.job_error.contains("enqueue"))
    }
    assert_eq(@gitops.branch_sha(dir, "master"), advanced)
    assert_eq(@db_test.merge_ref_event_count(pool), 0)
    ignore(queue_test_commit(dir, "first", advanced, "first.txt", "first\n"))
    let updated = @collaboration.refresh_merge_request(
      pool,
      scope,
      dir,
      @collaboration.require_merge_request(pool, scope, first.number),
    )
    @collaboration.prepare_merge_checks(pool, scope, dir, updated, actor~)
    poll_merge_checks(pool, root)
    @collaboration.enqueue_merge(
      pool,
      scope,
      dir,
      actor,
      updated.number,
      observed_merge(updated),
    )
    assert_eq(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").length(),
      1,
    )
  })
}

///|
async test "strict queue removes a stale follower while the leader still contains the real target" {
  with_queue_fixture(
    @collaboration.MergeQueuePolicy::default(),
    advance_leader=true,
    check_policy="strict",
    (pool, root, scope, actor, first, second, base) => {
      let dir = protocol_repo.git_dir(root)
      let head = @gitops.branch_sha(dir, "external")
      ignore(
        @gitops.merge_git(dir, ["update-ref", "refs/heads/master", head, base]),
      )
      poll_queue_fixture(pool, root)
      poll_queue_fixture(pool, root)
      let remaining = @collaboration.merge_queue_items(
        pool,
        scope,
        Some(actor),
        "master",
      )
      assert_eq(remaining.map(g => g.number.0), [first.number])
      assert_eq(
        @collaboration.require_merge_request(pool, scope, second.number).job_status,
        "failed",
      )
      assert_eq(@gitops.branch_sha(dir, "master"), head)
    },
  )
}
