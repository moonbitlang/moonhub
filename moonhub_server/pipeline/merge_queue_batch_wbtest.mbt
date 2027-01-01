///|
async fn drive_merge_group_run(
  coordinator : PipelineFixture,
  should_fail : async (String) -> Bool,
) -> Int32 {
  let mut completed = 0
  for _ in 0..<8 {
    let token = @identity.random_hex(32)
    let claim = coordinator.runtime.claim(provider_secret, {
      version: 1,
      assignment_version: 20,
      capabilities: [
        "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
        "secrets", "reports", "containers",
      ],
      request_id: @identity.random_hex(16),
      attempt_token: token,
      runner_os: None,
      environments: None,
    })
    guard claim is Some(claimed) else { break }
    let attempt = @runtime.parse_attempt_id(claimed.attempt_id)
    let head_sha = claimed.commit_sha
    ignore(coordinator.runtime.start(attempt, token, 1))
    let failed = should_fail(head_sha)
    ignore(
      coordinator.runtime.complete(
        attempt,
        token,
        completion(conclusion=if failed { "failure" } else { "success" }),
      ),
    )
    completed += 1
  }
  completed
}

///|
async test "batched merge queue merges 4 healthy PRs with exactly 1 merge_group CI run" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, protocol_repo)
    let dir = protocol_repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, merge_group_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))

    let policy : @collaboration.MergeQueuePolicy = {
      ..@collaboration.MergeQueuePolicy::default(),
      minimum_batch: @v1.Count::new(4L),
      maximum_batch: @v1.Count::new(4L),
      batch_wait_minutes: @v1.Count::new(5L),
      build_concurrency: @v1.Count::new(2L),
      queue_mode: Some("batched"),
    }
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [@v1.RequiredCheck::Workflow(".github/workflows/build.yml")],
        allow_self_approval: false,
        merge_queue: Set(policy),
      }),
    )

    let mrs : Array[@collaboration.MergeRequest] = []
    for i = 1; i <= 4; i = i + 1 {
      let branch = "batch-ok-\{i}"
      ignore(queue_test_commit(dir, branch, base, "ok-\{i}.txt", "ok \{i}\n"))
      let mr = @collaboration.create_merge_request(
        pool,
        scope,
        dir,
        actor,
        "Batch OK \{i}",
        "",
        branch,
        "master",
        false,
        authorize_checks=true,
      )
      mrs.push(mr)
    }
    while run_next_merge_check(pool, root) {

    }
    for mr in mrs {
      let live = @collaboration.require_merge_request(pool, scope, mr.number)
      @collaboration.enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        live.number,
        observed_merge(live),
        authorize_queue_checks=true,
      )
    }

    let coordinator = merge_check_provider(pool)
    // 1 poll creates ONE batch group for all 4 PRs and starts ONE merge_group run.
    poll_queue_fixture(pool, root)
    let runs_triggered = drive_merge_group_run(coordinator, _ => false)
    assert_eq(runs_triggered, 1)

    // Next queue poll sees the single batch passed and publishes all 4 PRs atomically.
    poll_queue_fixture(pool, root)
    for mr in mrs {
      let live = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(live.status, "merged")
    }
    let tree = @gitops.merge_git(dir, ["ls-tree", "--name-only", "master"])
    for i = 1; i <= 4; i = i + 1 {
      assert_true(tree.contains("ok-\{i}.txt"))
    }
  })
}

///|
async test "batched merge queue bisects a 4-PR batch on failure, evicts only poisoned PR #3, and merges PRs #1, #2, #4" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, protocol_repo)
    let dir = protocol_repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, merge_group_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))

    let policy : @collaboration.MergeQueuePolicy = {
      ..@collaboration.MergeQueuePolicy::default(),
      minimum_batch: @v1.Count::new(4L),
      maximum_batch: @v1.Count::new(4L),
      batch_wait_minutes: @v1.Count::new(1L),
      build_concurrency: @v1.Count::new(2L),
      queue_mode: Some("batched"),
    }
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [@v1.RequiredCheck::Workflow(".github/workflows/build.yml")],
        allow_self_approval: false,
        merge_queue: Set(policy),
      }),
    )

    let mrs : Array[@collaboration.MergeRequest] = []
    for i = 1; i <= 4; i = i + 1 {
      let branch = "bisect-\{i}"
      let file = if i == 3 { "poison.txt" } else { "clean-\{i}.txt" }
      ignore(queue_test_commit(dir, branch, base, file, "payload \{i}\n"))
      let mr = @collaboration.create_merge_request(
        pool,
        scope,
        dir,
        actor,
        "Bisect \{i}",
        "",
        branch,
        "master",
        false,
        authorize_checks=true,
      )
      mrs.push(mr)
    }
    while run_next_merge_check(pool, root) {

    }
    for mr in mrs {
      let live = @collaboration.require_merge_request(pool, scope, mr.number)
      @collaboration.enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        live.number,
        observed_merge(live),
        authorize_queue_checks=true,
      )
    }

    let coordinator = merge_check_provider(pool)
    let mut total_runs = 0
    for _ in 0..<24 {
      poll_queue_fixture(pool, root)
      total_runs += drive_merge_group_run(coordinator, sha => {
        let files = @gitops.merge_git(dir, ["ls-tree", "--name-only", sha])
        files.contains("poison.txt")
      })
      let items = @collaboration.merge_queue_items(
        pool,
        scope,
        Some(actor),
        "master",
      )
      if items.is_empty() {
        break
      }
    }
    assert_eq(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").length(),
      0,
    )
    assert_true(total_runs <= 6)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[0].number).status,
      "merged",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[1].number).status,
      "merged",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[2].number).status,
      "open",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[3].number).status,
      "merged",
    )
    let tree = @gitops.merge_git(dir, ["ls-tree", "--name-only", "master"])
    assert_true(tree.contains("clean-1.txt"))
    assert_true(tree.contains("clean-2.txt"))
    assert_false(tree.contains("poison.txt"))
    assert_true(tree.contains("clean-4.txt"))
  })
}

///|
async test "stack-aware merge queue publishes a 3-layer stack atomically and cascades eviction on failure" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, protocol_repo)
    let dir = protocol_repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, merge_group_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))

    let policy : @collaboration.MergeQueuePolicy = {
      ..@collaboration.MergeQueuePolicy::default(),
      minimum_batch: @v1.Count::new(1L),
      maximum_batch: @v1.Count::new(4L),
      batch_wait_minutes: @v1.Count::new(1L),
      build_concurrency: @v1.Count::new(2L),
      queue_mode: Some("batched"),
    }
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [@v1.RequiredCheck::Workflow(".github/workflows/build.yml")],
        allow_self_approval: false,
        merge_queue: Set(policy),
      }),
    )

    let coordinator = merge_check_provider(pool)

    // Stack A (healthy 3 layers): st-1 -> master, st-2 -> st-1, st-3 -> st-2
    let s1 = queue_test_commit(dir, "st-1", base, "st1.txt", "1\n")
    let s2 = queue_test_commit(dir, "st-2", s1, "st2.txt", "2\n")
    ignore(queue_test_commit(dir, "st-3", s2, "st3.txt", "3\n"))
    let mr1 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Stack 1",
      "",
      "st-1",
      "master",
      false,
      authorize_checks=true,
    )
    let mr2 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Stack 2",
      "",
      "st-2",
      "st-1",
      false,
      authorize_checks=true,
    )
    let mr3 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Stack 3",
      "",
      "st-3",
      "st-2",
      false,
      authorize_checks=true,
    )
    while run_next_merge_check(pool, root) {

    }
    let mr1 = @collaboration.require_merge_request(pool, scope, mr1.number)
    let mr2 = @collaboration.require_merge_request(pool, scope, mr2.number)
    let mr3 = @collaboration.require_merge_request(pool, scope, mr3.number)
    let observed : Map[Int64, @collaboration.ObservedMerge] = Map::from_array([
      (mr1.number, observed_merge(mr1)),
      (mr2.number, observed_merge(mr2)),
      (mr3.number, observed_merge(mr3)),
    ])
    let queued = @collaboration.enqueue_merge_stack(
      pool,
      scope,
      dir,
      actor,
      mr3.number,
      observed,
      authorize_queue_checks=true,
    )
    assert_eq(queued.length(), 3)

    // Single merge_group run publishes all 3 stacked layers atomically!
    poll_queue_fixture(pool, root)
    assert_eq(drive_merge_group_run(coordinator, _ => false), 1)
    poll_queue_fixture(pool, root)
    for mr in [mr1, mr2, mr3] {
      assert_eq(
        @collaboration.require_merge_request(pool, scope, mr.number).status,
        "merged",
      )
    }
    let master_after_ok = @gitops.branch_sha(dir, "master")
    let tree = @gitops.merge_git(dir, ["ls-tree", "--name-only", "master"])
    assert_true(tree.contains("st1.txt"))
    assert_true(tree.contains("st2.txt"))
    assert_true(tree.contains("st3.txt"))

    // Stack B (failing 3 layers): failing stack atomically evicts all 3 layers without advancing master.
    let b1 = queue_test_commit(
      dir, "bad-1", master_after_ok, "bad1.txt", "b1\n",
    )
    let b2 = queue_test_commit(dir, "bad-2", b1, "bad2.txt", "b2\n")
    ignore(queue_test_commit(dir, "bad-3", b2, "bad3.txt", "b3\n"))
    let bmr1 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Bad 1",
      "",
      "bad-1",
      "master",
      false,
      authorize_checks=true,
    )
    let bmr2 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Bad 2",
      "",
      "bad-2",
      "bad-1",
      false,
      authorize_checks=true,
    )
    let bmr3 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Bad 3",
      "",
      "bad-3",
      "bad-2",
      false,
      authorize_checks=true,
    )
    while run_next_merge_check(pool, root) {

    }
    let bmr1 = @collaboration.require_merge_request(pool, scope, bmr1.number)
    let bmr2 = @collaboration.require_merge_request(pool, scope, bmr2.number)
    let bmr3 = @collaboration.require_merge_request(pool, scope, bmr3.number)
    let bad_obs : Map[Int64, @collaboration.ObservedMerge] = Map::from_array([
      (bmr1.number, observed_merge(bmr1)),
      (bmr2.number, observed_merge(bmr2)),
      (bmr3.number, observed_merge(bmr3)),
    ])
    ignore(
      @collaboration.enqueue_merge_stack(
        pool,
        scope,
        dir,
        actor,
        bmr3.number,
        bad_obs,
        authorize_queue_checks=true,
      ),
    )
    poll_queue_fixture(pool, root)
    assert_eq(drive_merge_group_run(coordinator, _ => true), 1)
    poll_queue_fixture(pool, root)
    assert_eq(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").length(),
      0,
    )
    for mr in [bmr1, bmr2, bmr3] {
      assert_eq(
        @collaboration.require_merge_request(pool, scope, mr.number).status,
        "open",
      )
    }
    assert_eq(@gitops.branch_sha(dir, "master"), master_after_ok)
  })
}

///|
async test "batched merge queue resolves cross-PR semantic conflict cleanly without infinite loops" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, protocol_repo)
    let dir = protocol_repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, merge_group_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))

    let policy : @collaboration.MergeQueuePolicy = {
      ..@collaboration.MergeQueuePolicy::default(),
      minimum_batch: @v1.Count::new(2L),
      maximum_batch: @v1.Count::new(4L),
      batch_wait_minutes: @v1.Count::new(1L),
      build_concurrency: @v1.Count::new(2L),
      queue_mode: Some("batched"),
    }
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [@v1.RequiredCheck::Workflow(".github/workflows/build.yml")],
        allow_self_approval: false,
        merge_queue: Set(policy),
      }),
    )

    // PR 1 adds alpha.txt; PR 2 adds beta.txt; PR 3 adds gamma.txt.
    // Either alpha.txt or beta.txt alone is healthy, but alpha.txt + beta.txt together fails CI!
    ignore(queue_test_commit(dir, "sem-1", base, "alpha.txt", "a\n"))
    ignore(queue_test_commit(dir, "sem-2", base, "beta.txt", "b\n"))
    ignore(queue_test_commit(dir, "sem-3", base, "gamma.txt", "g\n"))
    let mr1 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Semantic 1",
      "",
      "sem-1",
      "master",
      false,
      authorize_checks=true,
    )
    let mr2 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Semantic 2",
      "",
      "sem-2",
      "master",
      false,
      authorize_checks=true,
    )
    let mr3 = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      "Semantic 3",
      "",
      "sem-3",
      "master",
      false,
      authorize_checks=true,
    )
    while run_next_merge_check(pool, root) {

    }
    for mr in [mr1, mr2, mr3] {
      let live = @collaboration.require_merge_request(pool, scope, mr.number)
      @collaboration.enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        live.number,
        observed_merge(live),
        authorize_queue_checks=true,
      )
    }

    let coordinator = merge_check_provider(pool)
    let mut runs = 0
    for _ in 0..<24 {
      poll_queue_fixture(pool, root)
      runs += drive_merge_group_run(coordinator, sha => {
        let files = @gitops.merge_git(dir, ["ls-tree", "--name-only", sha])
        files.contains("alpha.txt") && files.contains("beta.txt")
      })
      if @collaboration.merge_queue_items(pool, scope, Some(actor), "master").is_empty() {
        break
      }
    }
    assert_eq(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").length(),
      0,
    )
    assert_true(runs <= 8)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr1.number).status,
      "merged",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr2.number).status,
      "open",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr3.number).status,
      "merged",
    )
    let tree = @gitops.merge_git(dir, ["ls-tree", "--name-only", "master"])
    assert_true(tree.contains("alpha.txt"))
    assert_false(tree.contains("beta.txt"))
    assert_true(tree.contains("gamma.txt"))
  })
}

///|
async test "batched merge queue preserves in-flight prefix batch when another PR arrives and leaks zero groups" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, protocol_repo)
    let dir = protocol_repo.git_dir(root)
    let base = @test_support.workflow_commit(dir, merge_group_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))

    let policy : @collaboration.MergeQueuePolicy = {
      ..@collaboration.MergeQueuePolicy::default(),
      minimum_batch: @v1.Count::new(2L),
      maximum_batch: @v1.Count::new(3L),
      batch_wait_minutes: @v1.Count::new(1L),
      build_concurrency: @v1.Count::new(2L),
      queue_mode: Some("batched"),
    }
    @collaboration.save_branch_rule(
      pool,
      scope,
      dir,
      actor,
      "master",
      Protect({
        approvals: 0L,
        checks: [@v1.RequiredCheck::Workflow(".github/workflows/build.yml")],
        allow_self_approval: false,
        merge_queue: Set(policy),
      }),
    )

    let mrs : Array[@collaboration.MergeRequest] = []
    for i = 1; i <= 4; i = i + 1 {
      let branch = "prefix-batch-\{i}"
      ignore(queue_test_commit(dir, branch, base, "p-\{i}.txt", "ok \{i}\n"))
      let mr = @collaboration.create_merge_request(
        pool,
        scope,
        dir,
        actor,
        "Prefix Batch \{i}",
        "",
        branch,
        "master",
        false,
        authorize_checks=true,
      )
      mrs.push(mr)
    }
    while run_next_merge_check(pool, root) {

    }

    // Enqueue PR #1 and PR #2 first and trigger Group 1 for [1, 2].
    for i in 0..<2 {
      let live = @collaboration.require_merge_request(
        pool,
        scope,
        mrs[i].number,
      )
      @collaboration.enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        live.number,
        observed_merge(live),
        authorize_queue_checks=true,
      )
    }
    poll_queue_fixture(pool, root)

    // Enqueue PR #3 and PR #4 while Group 1 ([1, 2]) is still checking.
    for i in 2..<4 {
      let live = @collaboration.require_merge_request(
        pool,
        scope,
        mrs[i].number,
      )
      @collaboration.enqueue_merge(
        pool,
        scope,
        dir,
        actor,
        live.number,
        observed_merge(live),
        authorize_queue_checks=true,
      )
    }
    poll_queue_fixture(pool, root)

    // Only Group 1's single merge_group run should be pending/claimed — no duplicate [1, 2, 3] group!
    let coordinator = merge_check_provider(pool)
    assert_eq(drive_merge_group_run(coordinator, _ => false), 1)

    // Next poll publishes [1, 2] and starts Group 2 for [3, 4].
    poll_queue_fixture(pool, root)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[0].number).status,
      "merged",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[1].number).status,
      "merged",
    )
    poll_queue_fixture(pool, root)
    assert_eq(drive_merge_group_run(coordinator, _ => false), 1)

    // Next poll publishes [3, 4]; queue and all temporary batch refs drain cleanly.
    poll_queue_fixture(pool, root)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[2].number).status,
      "merged",
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mrs[3].number).status,
      "merged",
    )
    assert_eq(
      @collaboration.merge_queue_items(pool, scope, Some(actor), "master").length(),
      0,
    )
    while @collaboration.run_next_merge_queue(pool, root) {

    }
    let leftover = @gitops.merge_git(dir, [
      "for-each-ref", "--format=%(refname)", "refs/heads/gh-readonly-queue/",
    ]).trim()
    assert_eq(leftover, "")
  })
}
