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
  let sha = @gitops.merge_git(dir, [
      "commit-tree",
      tree,
      "-p",
      base,
      "-m",
      "Add " + file,
    ])
    .trim()
    .to_owned()
  ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/" + branch, sha]))
  sha
}

///|
async fn poll_queue_fixture(pool : @database.Database, root : String) -> Unit {
  pool.with_client(client => {
    ignore(client.execute("UPDATE merge_queue_entry SET poll_after = 0"))
    ignore(client.execute("UPDATE merge_queue_group SET retry_after = 0"))
  })
  ignore(@collaboration.run_next_merge_queue(pool, root))
  ignore(run_next_merge_group_workflow(pool, root))
}

///|
async fn with_queue_fixture(
  policy : @collaboration.MergeQueuePolicy,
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
    ignore(queue_test_commit(dir, "first", base, "first.txt", "first\n"))
    ignore(queue_test_commit(dir, "second", base, "second.txt", "second\n"))
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(
            ".github/workflows/build.yml::job::Required tests",
          ),
        ],
        allow_self_approval: false,
        merge_queue: Set(policy),
      }),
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
    @collaboration.enqueue_merge(pool, scope, actor, first, first.version)
    @collaboration.enqueue_merge(pool, scope, actor, second, second.version)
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
async test "merge queue publishes passing batches at their tested tip" {
  let policy = {
    ..@collaboration.MergeQueuePolicy::default(),
    minimum_batch: @v1.Count::new(2L),
    maximum_batch: @v1.Count::new(2L),
    merge_method: "squash",
  }
  with_queue_fixture(policy, (pool, root, scope, actor, first, second, base) => {
    let dir = protocol_repo.git_dir(root)
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    let groups = @collaboration.merge_queue_items(
      pool,
      scope,
      Some(actor),
      "master",
    )
    let coordinator = merge_check_provider(pool)
    finish_merge_check(coordinator)
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), base)
    finish_merge_check(coordinator)
    poll_queue_fixture(pool, root)
    assert_eq(@gitops.branch_sha(dir, "master"), groups[1].candidate_sha)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, first.number).merged_sha,
      groups[0].candidate_sha,
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, second.number).merged_sha,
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
      @collaboration.require_merge_request(pool, scope, first.number).status,
      "merged",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, second.number).status,
      "merged",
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
    pool.with_client(client => {
      let rows = client.query_all(
        "SELECT old_sha, new_sha FROM repository_ref_event WHERE source_key LIKE 'merge:%'",
      )
      assert_eq(rows.length(), 1)
      assert_eq((rows[0].get_name("old_sha") : String), base)
      assert_eq((rows[0].get_name("new_sha") : String), groups[1].candidate_sha)
      assert_eq(
        client
        .query_all("SELECT id FROM webhook_event WHERE kind = 'merge_group'")
        .length(),
        2,
      )
    })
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
      actor,
      second,
      second.version,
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
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE merge_queue_group SET deadline = 0 WHERE entry_id = ?",
          params=[active[0].id],
        ),
      )
    })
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
  with_queue_fixture(policy, (pool, root, scope, actor, first, second, base) => {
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
    pool.with_client(client => {
      client.with_transaction(tx => {
        for position, mr in [first, second] {
          let candidate = candidates[position]
          ignore(
            tx.execute(
              "UPDATE merge_job SET status = 'running', result_sha = ? WHERE merge_request_id = ?",
              params=[candidate.candidate_sha, mr.id],
            ),
          )
          ignore(
            tx.execute(
              "UPDATE merge_queue_entry SET batch_base_sha = ?, batch_group_id = (SELECT id FROM merge_queue_group WHERE entry_id = ?), batch_position = ?, batch_last = ? WHERE id = ?",
              params=[
                base,
                candidate.id,
                position.to_int64(),
                position == 1,
                candidate.id,
              ],
            ),
          )
        }
        ignore(
          tx.execute(
            "INSERT INTO repository_webhook(repository_id, creator_id, url, secret, events) VALUES (?, ?, 'https://example.com/hook', 'fixture', 'push')",
            params=[scope.id, actor.id],
          ),
        )
      })
    })
    let first_sha = candidates[0].candidate_sha
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--stdin"],
        input="start\nupdate refs/heads/master \{tip} \{base}\ncreate refs/moonhub/merges/\{first.id} \{first_sha}\ncreate refs/moonhub/merges/\{second.id} \{tip}\nprepare\ncommit\n",
      ),
    )
    poll_queue_fixture(pool, root)
    poll_queue_fixture(pool, root)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, first.number).merged_sha,
      first_sha,
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, second.number).merged_sha,
      tip,
    )
    pool.with_client(client => {
      let events = client.query_all(
        "SELECT payload FROM webhook_event WHERE kind = 'push' AND event_key LIKE 'merge-push:%'",
      )
      assert_eq(events.length(), 1)
      assert_true(
        @json.parse((events[0].get_name("payload") : String))
        is { "before": String(previous), "after": String(next), .. } &&
        previous == base &&
        next == tip,
      )
      assert_eq(
        client
        .query_all(
          "SELECT id FROM repository_ref_event WHERE source_key LIKE 'merge:%'",
        )
        .length(),
        1,
      )
    })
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
