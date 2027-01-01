///|
let protocol_repo : @domain.RepoId = { owner: "alice", name: "demo", }

///|
let provider_secret : String = "a".repeat(64)

///|
let attempt_secret : String = "b".repeat(64)

///|
fn claim_request(
  id~ : String = "1",
  secret~ : String = attempt_secret,
) -> @protocol.ClaimRequest {
  {
    environments: None,
    runner_os: None,
    version: 1,
    assignment_version: 20,
    capabilities: [
      "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
      "secrets", "reports", "containers",
    ],
    request_id: id.repeat(32),
    attempt_token: secret,
  }
}

///|
fn log_request(sequence : Int64, text : String) -> @protocol.LogRequest {
  {
    version: 1,
    sequence: sequence.to_string(),
    step_id: "check",
    stream: "stdout",
    text,
  }
}

///|
fn completion(
  conclusion~ : String = "success",
  last~ : Int64 = 0L,
) -> @protocol.CompleteRequest {
  {
    version: 1,
    conclusion,
    last_log_sequence: last.to_string(),
    outputs: Map([]),
  }
}

///|
let dag_workflow : String =
  #|name: DAG
  #|on: workflow_dispatch
  #|jobs:
  #|  build:
  #|    runs-on: [self-hosted, linux]
  #|    steps:
  #|      - id: build
  #|        run: echo build
  #|  test:
  #|    needs: build
  #|    runs-on: self-hosted
  #|    steps:
  #|      - id: test
  #|        run: echo test
  #|  deploy:
  #|    needs: [test]
  #|    runs-on: self-hosted
  #|    steps:
  #|      - id: deploy
  #|        run: echo deploy

///|
async fn with_dag_fixture(
  f : async (
    PipelineFixture,
    @database.Database,
    @domain.RepoId,
    @runtime.Run,
    String,
  ) -> Unit,
  org~ : Bool = false,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = if org {
      @test_support.move_demo_to_workshop(pool, root)
    } else {
      { owner: "alice", name: "demo", }
    }
    ignore(@test_support.workflow_commit(repo.git_dir(root), dag_workflow))
    let coordinator = test_services(pool)
    let provider_token = @identity.random_hex(32)
    ignore(
      coordinator.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "dag-provider",
        provider_token,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let run = create_run(
      pool,
      root,
      @identity.active_user_by_name(pool, "alice"),
      repo,
      "pipeline",
      ".github/workflows/build.yml",
    )
    f(coordinator, pool, repo, run, provider_token)
  })
}

///|
async fn claim_dag_attempt(
  coordinator : PipelineFixture,
  provider_token : String,
) -> (@protocol.Assignment, String) {
  let attempt_token = @identity.random_hex(32)
  let assignment = coordinator.runtime
    .claim(provider_token, {
      environments: None,
      version: 1,
      runner_os: None,
      assignment_version: 20,
      capabilities: [
        "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
        "secrets", "reports", "containers",
      ],
      request_id: @identity.random_hex(16),
      attempt_token,
    })
    .unwrap()
  (assignment, attempt_token)
}

///|
async test "claim advances a multi-job DAG after each successful attempt" {
  with_dag_fixture((coordinator, pool, repo, run, provider_token) => {
    let (build, build_token) = claim_dag_attempt(coordinator, provider_token)
    assert_eq(build.job.id, "build")
    ignore(
      coordinator.runtime.start(
        @runtime.parse_attempt_id(build.attempt_id),
        build_token,
        1,
      ),
    )
    ignore(
      coordinator.runtime.complete(
        @runtime.parse_attempt_id(build.attempt_id),
        build_token,
        completion(),
      ),
    )
    let (test_assignment, test_token) = claim_dag_attempt(
      coordinator, provider_token,
    )
    assert_eq(test_assignment.job.id, "test")
    ignore(
      coordinator.runtime.start(
        @runtime.parse_attempt_id(test_assignment.attempt_id),
        test_token,
        1,
      ),
    )
    ignore(
      coordinator.runtime.complete(
        @runtime.parse_attempt_id(test_assignment.attempt_id),
        test_token,
        completion(),
      ),
    )
    let (deploy_assignment, deploy_token) = claim_dag_attempt(
      coordinator, provider_token,
    )
    assert_eq(deploy_assignment.job.id, "deploy")
    ignore(
      coordinator.runtime.start(
        @runtime.parse_attempt_id(deploy_assignment.attempt_id),
        deploy_token,
        1,
      ),
    )
    ignore(
      coordinator.runtime.complete(
        @runtime.parse_attempt_id(deploy_assignment.attempt_id),
        deploy_token,
        completion(),
      ),
    )
    assert_true(
      @runtime.get_run(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        repo,
        run.number,
      ).state
      is Completed(_),
    )
    let jobs = @runtime.list_jobs(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      repo,
      run.number,
    )
    assert_true(
      jobs.all(job => job.state is Completed && job.conclusion is Some(Success)),
    )
  })
}

///|
async test "failed DAG dependencies skip all downstream jobs" {
  with_dag_fixture((coordinator, pool, repo, run, provider_token) => {
    let build_token = @identity.random_hex(32)
    let build = coordinator.runtime
      .claim(provider_token, {
        environments: None,
        version: 1,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token: build_token,
      })
      .unwrap()
    ignore(
      coordinator.runtime.start(
        @runtime.parse_attempt_id(build.attempt_id),
        build_token,
        1,
      ),
    )
    ignore(
      coordinator.runtime.complete(
        @runtime.parse_attempt_id(build.attempt_id),
        build_token,
        completion(conclusion="failure"),
      ),
    )
    assert_true(
      coordinator.runtime.claim(provider_token, {
        environments: None,
        version: 1,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token: @identity.random_hex(32),
      })
      is None,
    )
    let jobs = @runtime.list_jobs(
      pool,
      @identity.active_user_by_name(pool, "alice"),
      repo,
      run.number,
    )
    assert_true(
      jobs.iter().find_first(job => job.job_key == "build").unwrap().conclusion
      is Some(Failure),
    )
    for key in ["test", "deploy"] {
      let job = jobs.iter().find_first(job => job.job_key == key).unwrap()
      assert_true(job.state is Completed)
      assert_true(job.conclusion is Some(Skipped))
    }
    assert_true(
      @runtime.get_run(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        repo,
        run.number,
      ).state
      is Completed(Failure),
    )
  })
}

///|
async fn with_protocol_fixture(
  f : async (
    PipelineFixture,
    @database.Database,
    String,
    @runtime.Run,
    @runtime.Provider,
    Ref[Int64],
  ) -> Unit,
  workflow~ : String = @test_support.single_job_workflow,
  inputs~ : Map[String, Json] = Map([]),
  org~ : Bool = false,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let repo = if org {
      @test_support.move_demo_to_workshop(pool, root)
    } else {
      protocol_repo
    }
    let clock = Ref(1700000000000L)
    let coordinator = test_services(pool, clock=() => clock.val)
    let admin = @identity.active_user_by_name(pool, "admin")
    let provider = coordinator.runtime.create_provider(
      admin,
      "default",
      provider_secret,
      ["self-hosted", "linux"],
      [repo],
    )
    ignore(@test_support.workflow_commit(repo.git_dir(root), workflow))
    let run = create_run(
      pool,
      root,
      @identity.active_user_by_name(pool, "alice"),
      repo,
      "pipeline",
      ".github/workflows/build.yml",
      inputs=Some(@dispatch.DispatchInputs::decode(Json(inputs))),
    )
    f(coordinator, pool, root, run, provider, clock)
  })
}

///|
async test "provider ensure is idempotent and refuses credential replacement" {
  with_protocol_fixture((coordinator, pool, _, _, provider, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let ensured = coordinator.runtime.ensure_provider(
      admin,
      provider.name,
      provider_secret,
      ["self-hosted", "linux"],
      [protocol_repo],
    )
    assert_eq(ensured.id, provider.id)
    assert_eq(@db_test.provider_count(pool), 1)
    try
      ignore(
        coordinator.runtime.ensure_provider(
          admin,
          provider.name,
          "c".repeat(64),
          ["self-hosted", "linux"],
          [protocol_repo],
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("provider ensure replaced an existing credential")
    }
  })
}

///|
async test "bound executions reject other instances and cannot complete before steps succeed" {
  with_protocol_fixture((coordinator, pool, _, run, _, _) => {
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    let nonce = "e".repeat(32)
    assert_eq(
      coordinator.runtime.start(id, attempt_secret, 1, execution_id=nonce).execution_id,
      nonce,
    )
    assert_eq(
      coordinator.runtime.start(id, attempt_secret, 1, execution_id=nonce).execution_id,
      nonce,
    )
    for execution_id in [None, Some("f".repeat(32))] {
      try
        ignore(coordinator.runtime.start(id, attempt_secret, 1, execution_id?))
      catch {
        @runtime.Conflict(_) => ()
        err => raise err
      } noraise {
        _ => fail("another execution attached to a live attempt")
      }
    }
    try
      ignore(coordinator.runtime.complete(id, attempt_secret, completion()))
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("completed before executing any step")
    }
    let running : @protocol.StepRequest = {
      version: 1,
      step_id: "check",
      report: Running,
    }
    ignore(coordinator.runtime.update_step(id, attempt_secret, running))
    ignore(coordinator.runtime.update_step(id, attempt_secret, running))
    let done = { ..running, report: Finished(Success), }
    ignore(coordinator.runtime.update_step(id, attempt_secret, done))
    ignore(coordinator.runtime.update_step(id, attempt_secret, done))
    ignore(coordinator.runtime.complete(id, attempt_secret, completion()))
    let state = coordinator.runtime.read_steps(
      @identity.active_user_by_name(pool, "alice"),
      protocol_repo,
      run.number,
      id,
    )
    assert_eq(state.length(), 1)
    assert_eq(state[0].progress.state(), "success")
  })
}

///|
async test "claim allocation is idempotent across coordinator restarts and does not leak credentials" {
  with_protocol_fixture((coordinator, pool, _, run, _, clock) => {
    let request = claim_request()
    let first = coordinator.runtime.claim(provider_secret, request).unwrap()
    let restarted = test_services(pool, clock=() => clock.val)
    let replay = restarted.runtime.claim(provider_secret, request).unwrap()
    assert_eq(ToJson::to_json(first), ToJson::to_json(replay))
    assert_eq(@protocol.parse_decimal(first.run_id).unwrap(), run.id.0)
    assert_eq(first.commit_sha, run.commit_sha)
    assert_eq(first.repository, "alice/demo")
    assert_true(!ToJson::to_json(first).stringify().contains(attempt_secret))
    assert_true(
      restarted.runtime.claim(
        provider_secret,
        claim_request(id="2", secret="d".repeat(64)),
      )
      is None,
    )
    try
      ignore(
        restarted.runtime.claim(
          provider_secret,
          claim_request(secret="c".repeat(64)),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("reused claim id with different token")
    }
    try
      ignore(
        restarted.runtime.start(
          @runtime.parse_attempt_id(first.attempt_id),
          provider_secret,
          1,
        ),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("provider token impersonated attempt")
    }
    assert_eq(@db_test.attempt_count(pool), 1)
    let row = @db_test.attempt_token_hash(pool)
    assert_eq((row.token_hash : String), @identity.hash_token(attempt_secret))
    assert_eq(
      (@db_test.provider_token_hash(pool) : String),
      @identity.hash_token(provider_secret),
    )
  })
}

///|
async test "only one provider claims a job and provider scope and labels are enforced" {
  with_protocol_fixture((coordinator, pool, _, _, _, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let other = "c".repeat(64)
    ignore(
      coordinator.runtime.create_provider(
        admin,
        "other",
        other,
        ["self-hosted", "linux"],
        [],
      ),
    )
    assert_true(
      coordinator.runtime.claim(other, claim_request(secret="d".repeat(64)))
      is None,
    )
    let first = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let other_provider : Int64 = @db_test.other_provider_id(pool)
    coordinator.runtime.set_provider_scope(
      admin,
      other_provider,
      @runtime.ProviderScope::parse("selected"),
      [protocol_repo],
    )
    assert_true(
      coordinator.runtime.claim(other, claim_request(secret="d".repeat(64)))
      is None,
    )
    assert_eq(
      @protocol.parse_decimal(first.job_id).unwrap(),
      @db_test.attempted_job_id(pool),
    )
    let alice = @identity.active_user_by_name(pool, "alice")
    try
      ignore(
        coordinator.runtime.create_provider(
          alice,
          "forged",
          "e".repeat(64),
          ["self-hosted", "linux"],
          [protocol_repo],
        ),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non-admin registered provider")
    }
  })
}

///|
async test "logs are ordered bounded idempotent and mask attempt credentials across chunks" {
  with_protocol_fixture((coordinator, pool, _, run, _, _) => {
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    try
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(1L, "early"),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("logged before starting")
    }
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    let first = log_request(1L, "token=" + attempt_secret[:32].to_owned())
    ignore(coordinator.runtime.append_log(id, attempt_secret, first))
    ignore(coordinator.runtime.append_log(id, attempt_secret, first))
    let reader = @identity.active_user_by_name(pool, "alice")
    assert_eq(
      coordinator.runtime.read_log_page(reader, protocol_repo, run.number, id).chunks
      .map(chunk => chunk.text)
      .join(""),
      "token=",
    )
    try
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(1L, "different"),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("changed duplicate log")
    }
    try
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(3L, "gap"),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted gap")
    }
    ignore(
      coordinator.runtime.append_log(
        id,
        attempt_secret,
        log_request(2L, attempt_secret[32:].to_owned() + "\n"),
      ),
    )
    let chunks = coordinator.runtime.read_log_page(
        reader,
        protocol_repo,
        run.number,
        id,
      ).chunks
    assert_eq(chunks.map(chunk => chunk.text).join(""), "token=***\n")
    assert_true(
      coordinator.runtime.read_log_page(
        reader,
        protocol_repo,
        run.number,
        id,
        after=@protocol.parse_decimal(chunks.last().unwrap().id).unwrap(),
      ).chunks.is_empty(),
    )
    try
      ignore(
        coordinator.runtime.complete(id, attempt_secret, completion(last=3L)),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("completed with unacknowledged logs")
    }
    let done = coordinator.runtime.complete(
      id,
      attempt_secret,
      completion(last=2L),
    )
    assert_eq(done.conclusion, "success")
    assert_eq(
      ToJson::to_json(
        coordinator.runtime.complete(id, attempt_secret, completion(last=2L)),
      ),
      ToJson::to_json(done),
    )
    try
      ignore(
        coordinator.runtime.complete(
          id,
          attempt_secret,
          completion(conclusion="failure", last=2L),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("overwrote completion")
    }
    assert_true(
      @runtime.get_run(pool, reader, protocol_repo, run.number).state
      is Completed(Success),
    )
    try
      ignore(
        coordinator.runtime.read_log_page(
          @identity.active_user_by_name(pool, "bob"),
          protocol_repo,
          run.number,
          id,
        ).chunks,
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("read private logs")
    }
  })
}

///|
async test "expired attempts become lost and never revive or overwrite a fresh attempt" {
  with_protocol_fixture((coordinator, pool, root, run, _, clock) => {
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    let lease = clock.val + @protocol.lease_ms
    clock.val += 30000L
    assert_eq(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).lease_until_ms,
      lease.to_string(),
    )
    clock.val = lease
    try ignore(coordinator.runtime.heartbeat(id, attempt_secret, 1)) catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("renewed expired lease")
    }
    assert_eq(coordinator.runtime.expire_attempts(), 1)
    assert_eq(coordinator.runtime.expire_attempts(), 0)
    let actor = @identity.active_user_by_name(pool, "alice")
    let expired = coordinator.runtime.read_log_page(
      actor,
      protocol_repo,
      run.number,
      id,
    )
    assert_true(
      expired.chunks[0].text.contains("[coordinator] Startup lease expired"),
    )
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run.number).state
      is Completed(Lost),
    )
    assert_true(
      coordinator.runtime.claim(
        provider_secret,
        claim_request(id="2", secret="d".repeat(64)),
      )
      is None,
    )
    try
      ignore(coordinator.runtime.claim(provider_secret, claim_request()))
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("revived lost claim")
    }
    let next = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let fresh = coordinator.runtime
      .claim(provider_secret, claim_request(id="2", secret="d".repeat(64)))
      .unwrap()
    assert_eq(@protocol.parse_decimal(fresh.run_id).unwrap(), next.id.0)
    try
      ignore(
        coordinator.runtime.complete(
          id,
          attempt_secret,
          completion(conclusion="failure"),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("late result changed lost attempt")
    }
    try
      ignore(
        coordinator.runtime.start(
          @runtime.parse_attempt_id(fresh.attempt_id),
          attempt_secret,
          1,
        ),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("old token controlled new attempt")
    }
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, next.number).state is Running,
    )
  })
}

///|
async test "job deadline is fixed at first start and heartbeats cannot extend it" {
  with_protocol_fixture((coordinator, pool, _, run, _, clock) => {
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    let start = coordinator.runtime.start(id, attempt_secret, 1)
    clock.val += 30000L
    let again = coordinator.runtime.start(id, attempt_secret, 1)
    assert_eq(
      @protocol.parse_decimal(again.lease_until_ms).unwrap(),
      @protocol.parse_decimal(start.lease_until_ms).unwrap(),
    )
    assert_eq(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).lease_until_ms,
      start.lease_until_ms,
    )
    clock.val = @protocol.parse_decimal(start.lease_until_ms).unwrap()
    assert_eq(coordinator.runtime.expire_attempts(), 1)
    assert_true(
      @runtime.get_run(
        pool,
        @identity.active_user_by_name(pool, "alice"),
        protocol_repo,
        run.number,
      ).state
      is Completed(TimedOut),
    )
  })
}

///|
async test "cancellation is durable wins completion races and cannot renew forever" {
  with_protocol_fixture((coordinator, pool, _, run, _, clock) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    coordinator.runtime.cancel_run(actor, protocol_repo, run.number)
    let first = coordinator.runtime.heartbeat(id, attempt_secret, 1)
    assert_true(first.cancel_requested)
    assert_eq(
      @protocol.parse_decimal(first.lease_until_ms).unwrap(),
      clock.val + @protocol.cancel_grace_ms,
    )
    clock.val += 5000L
    coordinator.runtime.cancel_run(actor, protocol_repo, run.number)
    assert_eq(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).lease_until_ms,
      first.lease_until_ms,
    )
    let result = coordinator.runtime.complete(id, attempt_secret, completion())
    assert_eq(result.conclusion, "cancelled")
    assert_eq((@db_test.reported_conclusion(pool) : String), "success")
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run.number).state
      is Completed(Cancelled),
    )
  })
}

///|
async test "queued cancellation creates no attempt and cancellation before start cannot execute" {
  with_protocol_fixture((coordinator, pool, root, run, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    coordinator.runtime.cancel_run(actor, protocol_repo, run.number)
    assert_true(
      coordinator.runtime.claim(provider_secret, claim_request()) is None,
    )
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run.number).state
      is Completed(Cancelled),
    )
    let next = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    coordinator.runtime.cancel_run(actor, protocol_repo, next.number)
    let start = coordinator.runtime.start(id, attempt_secret, 1)
    assert_true(start.cancel_requested)
    assert_eq(start.state, "leased")
    ignore(
      coordinator.runtime.complete(
        id,
        attempt_secret,
        completion(conclusion="cancelled"),
      ),
    )
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, next.number).state
      is Completed(Cancelled),
    )
  })
}

///|
async test "provider pause preserves active work but revocation requests cancellation" {
  with_protocol_fixture((coordinator, pool, _, _, provider, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    coordinator.runtime.set_provider_paused(admin, provider.id, true)
    assert_true(
      coordinator.runtime.claim(provider_secret, claim_request()) is None,
    )
    coordinator.runtime.set_provider_paused(admin, provider.id, false)
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    coordinator.runtime.set_provider_paused(admin, provider.id, true)
    assert_true(
      !coordinator.runtime.heartbeat(id, attempt_secret, 1).cancel_requested,
    )
    coordinator.runtime.revoke_provider(admin, provider.id)
    assert_true(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).cancel_requested,
    )
    try
      ignore(coordinator.runtime.claim(provider_secret, claim_request()))
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("revoked provider authenticated")
    }
    assert_eq(
      coordinator.runtime.complete(
        id,
        attempt_secret,
        completion(conclusion="cancelled"),
      ).conclusion,
      "cancelled",
    )
  })
}

///|
async test "revoked repository grant and revoked actor both stop active attempts" {
  let org_repo : @domain.RepoId = { owner: "workshop", name: "demo", }
  for revoke_actor in [false, true] {
    with_protocol_fixture(
      (coordinator, pool, _, run, provider, clock) => {
        let id = @runtime.parse_attempt_id(
          coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
        )
        ignore(coordinator.runtime.start(id, attempt_secret, 1))
        if revoke_actor {
          @db_test.set_team_role(pool, 3L, @db_test.alice_id, "member")
        } else {
          coordinator.runtime.set_provider_scope(
            @identity.active_user_by_name(pool, "admin"),
            provider.id,
            @runtime.ProviderScope::parse("selected"),
            [],
          )
        }
        assert_true(
          coordinator.runtime.heartbeat(id, attempt_secret, 1).cancel_requested,
        )
        clock.val += @protocol.cancel_grace_ms
        assert_eq(coordinator.runtime.expire_attempts(), 1)
        let page = coordinator.runtime.read_log_page(
          @identity.active_user_by_name(pool, "admin"),
          org_repo,
          run.number,
          id,
        )
        assert_true(
          page.chunks.last().unwrap().text.contains(
            "Cancellation grace period ended",
          ),
        )
        assert_true(
          @runtime.get_run(
            pool,
            @identity.active_user_by_name(pool, "admin"),
            org_repo,
            run.number,
          ).state
          is Completed(Lost),
        )
      },
      org=true,
    )
  }
}

///|
async test "log quotas and request versions reject updates without mutating state" {
  with_protocol_fixture((coordinator, _, _, _, _, _) => {
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    try ignore(coordinator.runtime.start(id, attempt_secret, 2)) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted unsupported version")
    }
    try
      ignore(coordinator.runtime.complete(id, attempt_secret, completion()))
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("success before execution")
    }
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    try
      ignore(
        coordinator.runtime.append_log(id, attempt_secret, {
          ..log_request(1L, "text"),
          step_id: "missing",
        }),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted a missing step")
    }
    try
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(@protocol.max_log_chunks + 1L, "text"),
        ),
      )
    catch {
      @runtime.LogLimit => ()
      err => raise err
    } noraise {
      _ => fail("accepted too many chunks")
    }
    try
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(1L, "x".repeat(8193)),
        ),
      )
    catch {
      @runtime.LogLimit => ()
      err => raise err
    } noraise {
      _ => fail("accepted oversized chunk")
    }
    for n = 1; n <= 128; n = n + 1 {
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(n.to_int64(), "x".repeat(8192)),
        ),
      )
    }
    try
      ignore(
        coordinator.runtime.append_log(
          id,
          attempt_secret,
          log_request(129L, "x"),
        ),
      )
    catch {
      @runtime.LogLimit => ()
      err => raise err
    } noraise {
      _ => fail("exceeded total log budget")
    }
    assert_eq(
      coordinator.runtime.heartbeat(id, attempt_secret, 1).log_sequence,
      "128",
    )
  })
}

///|
async test "claim logs and cancellation survive closing and reopening the durable database" {
  with_protocol_fixture((coordinator, pool, _, run, _, clock) => {
    let assignment = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    ignore(
      coordinator.runtime.start(
        @runtime.parse_attempt_id(assignment.attempt_id),
        attempt_secret,
        1,
      ),
    )
    ignore(
      coordinator.runtime.append_log(
        @runtime.parse_attempt_id(assignment.attempt_id),
        attempt_secret,
        log_request(1L, "one\n"),
      ),
    )
    let path = pool.git_hook_environment()["MOONHUB_POSTGRES_CONFIG"]
    @async.with_task_group(group => {
      let disk = @database.open_configured_database(group, postgres_config=path)
      let mut open = true
      defer (if open { disk.close() })
      let first = test_services(disk, clock=() => clock.val)
      ignore(
        first.runtime.append_log(
          @runtime.parse_attempt_id(assignment.attempt_id),
          attempt_secret,
          log_request(2L, "two\n"),
        ),
      )
      disk.close()
      open = false
      let reopened = @database.open_configured_database(
        group,
        postgres_config=path,
      )
      defer reopened.close()
      @database.initialize_db(reopened)
      let restored = test_services(reopened, clock=() => clock.val)
      let retry = restored.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      assert_eq(
        @runtime.parse_attempt_id(retry.attempt_id),
        @runtime.parse_attempt_id(assignment.attempt_id),
      )
      assert_eq(retry.state, "running")
      ignore(
        restored.runtime.append_log(
          @runtime.parse_attempt_id(retry.attempt_id),
          attempt_secret,
          log_request(2L, "two\n"),
        ),
      )
      let actor = @identity.active_user_by_name(reopened, "alice")
      assert_eq(
        restored.runtime.read_log_page(
          actor,
          protocol_repo,
          run.number,
          @runtime.parse_attempt_id(retry.attempt_id),
        ).chunks
        .map(chunk => chunk.text)
        .join(""),
        "one\ntwo\n",
      )
      restored.runtime.cancel_run(actor, protocol_repo, run.number)
      let third = test_services(reopened, clock=() => clock.val)
      assert_true(
        third.runtime.heartbeat(
          @runtime.parse_attempt_id(retry.attempt_id),
          attempt_secret,
          1,
        ).cancel_requested,
      )
      assert_eq(
        third.runtime.complete(
          @runtime.parse_attempt_id(retry.attempt_id),
          attempt_secret,
          completion(conclusion="cancelled", last=2L),
        ).conclusion,
        "cancelled",
      )
    })
  })
}

///|
async test "two consumers on separate PostgreSQL connections cannot allocate the same job" {
  with_protocol_fixture((coordinator, pool, _, _, _, clock) => {
    let other_token = "c".repeat(64)
    ignore(
      coordinator.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "second",
        other_token,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    let path = pool.git_hook_environment()["MOONHUB_POSTGRES_CONFIG"]
    @async.with_task_group(group => {
      let one = @database.open_configured_database(group, postgres_config=path)
      defer one.close()
      let two = @database.open_configured_database(group, postgres_config=path)
      defer two.close()
      let one_db = one
      let one = test_services(one, clock=() => clock.val)
      let two = test_services(two, clock=() => clock.val)
      let first = group.spawn(() => {
        @async.pause()
        one.runtime.claim(provider_secret, claim_request())
      })
      let second = group.spawn(() => {
        @async.pause()
        two.runtime.claim(other_token, claim_request(secret="d".repeat(64)))
      })
      let first = first.wait()
      let second = second.wait()
      assert_true(
        (first is Some(_) && second is None) ||
        (first is None && second is Some(_)),
      )
      assert_eq(@db_test.attempt_count(one_db), 1)
    })
  })
}

///|
async test "provider does not match missing labels and starts the root of a multi-job workflow" {
  @test_support.with_repository_test_data((pool, root) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let alice = @identity.active_user_by_name(pool, "alice")
    let coordinator = test_services(pool)
    ignore(
      coordinator.runtime.create_provider(
        admin,
        "default",
        provider_secret,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        @test_support.single_job_workflow.replace_all(
          old="self-hosted, linux",
          new="self-hosted, linux, arm64",
        ),
      ),
    )
    let mismatch = create_run(
      pool, root, alice, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    assert_true(
      coordinator.runtime.claim(provider_secret, claim_request()) is None,
    )
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        sample_workflow,
      ),
    )
    let multi = create_run(
      pool, root, alice, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let root_assignment = coordinator.runtime
      .claim(provider_secret, claim_request(id="2", secret="c".repeat(64)))
      .unwrap()
    assert_eq(root_assignment.job.id, "build")
    ignore(
      coordinator.runtime.start(
        @runtime.parse_attempt_id(root_assignment.attempt_id),
        "c".repeat(64),
        1,
      ),
    )
    ignore(
      coordinator.runtime.complete(
        @runtime.parse_attempt_id(root_assignment.attempt_id),
        "c".repeat(64),
        completion(),
      ),
    )
    assert_true(
      @runtime.get_run(pool, alice, protocol_repo, mismatch.number).state
      is Queued,
    )
    assert_true(
      @runtime.get_run(pool, alice, protocol_repo, multi.number).state
      is Running,
    )
  })
}

///|
async test "claim credentials cannot be promoted or reused and foreign attempts cannot read logs" {
  with_protocol_fixture((coordinator, pool, root, run, _, _) => {
    try
      ignore(
        coordinator.runtime.claim(
          provider_secret,
          claim_request(secret=provider_secret),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("reused provider credential for attempt")
    }
    let id = @runtime.parse_attempt_id(
      coordinator.runtime.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    try
      ignore(
        coordinator.runtime.create_provider(
          @identity.active_user_by_name(pool, "admin"),
          "promoted",
          attempt_secret,
          ["self-hosted", "linux"],
          [protocol_repo],
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("promoted attempt token to provider")
    }
    ignore(coordinator.runtime.start(id, attempt_secret, 1))
    let actor = @identity.active_user_by_name(pool, "alice")
    let other = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    try
      ignore(
        coordinator.runtime.read_log_page(
          actor,
          protocol_repo,
          other.number,
          id,
        ).chunks,
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("logs crossed run scope")
    }
    let partial = attempt_secret[:20].to_owned()
    ignore(
      coordinator.runtime.append_log(
        id,
        attempt_secret,
        log_request(1L, partial),
      ),
    )
    assert_eq(
      coordinator.runtime.read_log_page(actor, protocol_repo, run.number, id).chunks[0].text,
      "",
    )
    ignore(
      coordinator.runtime.complete(id, attempt_secret, completion(last=1L)),
    )
    assert_eq(
      coordinator.runtime.read_log_page(actor, protocol_repo, run.number, id).chunks
      .map(chunk => chunk.text)
      .join(""),
      "***",
    )
  })
}

///|
async test "MoonBit setup assignments and reruns retain the snapshotted toolchain version" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo = protocol_repo
    let actor = @identity.active_user_by_name(pool, "alice")
    let source =
      #|on: workflow_dispatch
      #|jobs:
      #|  check:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - uses: moonhub/checkout@v1
      #|      - uses: moonhub/setup-moonbit@v1
      #|        with: {version: 0.10.17+093cb8f9c}
      #|      - run: moon version --all
    let sha = @test_support.workflow_commit(repo.git_dir(root), source)
    let run = create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    assert_true(
      run.definition.jobs[0].steps[1].kind is SetupMoonBit(v) &&
      v.0 == "0.10.17+093cb8f9c",
    )
    ignore(
      @test_support.workflow_commit(
        repo.git_dir(root),
        source.replace_all(old="0.10.17+093cb8f9c", new="nightly"),
      ),
    )
    let coordinator = merge_check_provider(pool)
    let (assignment, token) = claim_dag_attempt(coordinator, provider_secret)
    assert_eq(assignment.version, @protocol.assignment_version)
    assert_eq(assignment.commit_sha, sha)
    assert_true(assignment.job.steps[0].kind is Checkout)
    assert_true(assignment.job.steps[1].kind is SetupMoonBit(_))
    assert_true(
      assignment.job.steps[1].kind is SetupMoonBit(v) &&
      v.0 == "0.10.17+093cb8f9c",
    )
    let decoded : @protocol.Assignment = @json.from_json(
      ToJson::to_json(assignment),
    )
    assert_true(
      decoded.job.steps[1].kind is SetupMoonBit(v) && v.0 == "0.10.17+093cb8f9c",
    )
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(coordinator.runtime.start(id, token, 1))
    ignore(coordinator.runtime.complete(id, token, completion()))
    let rerun = rerun_run(pool, root, actor, repo, run.number)
    assert_eq(rerun.commit_sha, sha)
    assert_eq(rerun.workflow_source, source)
    assert_eq(
      ToJson::to_json(rerun.definition),
      ToJson::to_json(run.definition),
    )
    let (again, _) = claim_dag_attempt(coordinator, provider_secret)
    assert_eq(again.version, @protocol.assignment_version)
    assert_true(
      again.job.steps[1].kind is SetupMoonBit(v) && v.0 == "0.10.17+093cb8f9c",
    )
  })
}

///|
async test "action assignments preserve templates and allow cleanup after failure without allowing false success" {
  let source = @test_support.single_job_workflow +
    (
      #|
      #|      - id: clean
      #|        if: always()
      #|        run: echo cleanup
    )
  with_protocol_fixture(
    (coordinator, pool, _, run, _, _) => {
      let assignment = coordinator.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      assert_eq(assignment.version, @protocol.assignment_version)
      assert_eq(assignment.job.steps[1].settings.condition, Some("always()"))
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(
        coordinator.runtime.start(
          id,
          attempt_secret,
          1,
          execution_id="e".repeat(32),
        ),
      )
      let running : @protocol.StepRequest = {
        version: 1,
        step_id: "check",
        report: Running,
      }
      ignore(coordinator.runtime.update_step(id, attempt_secret, running))
      ignore(
        coordinator.runtime.update_step(id, attempt_secret, {
          ..running,
          report: Finished(Failure(@protocol.StepExitCode::new(3))),
        }),
      )
      let cleanup = { ..running, step_id: "clean", }
      ignore(coordinator.runtime.update_step(id, attempt_secret, cleanup))
      ignore(
        coordinator.runtime.update_step(id, attempt_secret, {
          ..cleanup,
          report: Finished(Success),
        }),
      )
      try
        ignore(coordinator.runtime.complete(id, attempt_secret, completion()))
      catch {
        @runtime.Conflict(_) => ()
        err => raise err
      } noraise {
        _ => fail("failed action job reported success")
      }
      ignore(
        coordinator.runtime.complete(
          id,
          attempt_secret,
          completion(conclusion="failure"),
        ),
      )
      assert_true(
        @runtime.get_run(
          pool,
          @identity.active_user_by_name(pool, "alice"),
          protocol_repo,
          run.number,
        ).state
        is Completed(Failure),
      )
    },
    workflow=source,
  )
}

///|
async test "condition skips complete successfully but pending or failed steps cannot" {
  let source = @test_support.single_job_workflow + "\n        if: false"
  with_protocol_fixture(
    (coordinator, _, _, _, _, _) => {
      let assignment = coordinator.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(
        coordinator.runtime.start(
          id,
          attempt_secret,
          1,
          execution_id="e".repeat(32),
        ),
      )
      let running : @protocol.StepRequest = {
        version: 1,
        step_id: "check",
        report: Running,
      }
      ignore(coordinator.runtime.update_step(id, attempt_secret, running))
      ignore(
        coordinator.runtime.update_step(id, attempt_secret, {
          ..running,
          report: Finished(Skipped),
        }),
      )
      assert_eq(
        coordinator.runtime.complete(id, attempt_secret, completion()).conclusion,
        "success",
      )
    },
    workflow=source,
  )
}

///|
async test "new run-only workflows receive action runtime assignments" {
  with_protocol_fixture(
    (coordinator, _, _, _, _, _) => {
      let assignment = coordinator.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      assert_eq(assignment.version, @protocol.assignment_version)
      assert_true(assignment.job.script_backend() == Node)
      assert_true(
        assignment.job.steps.all(step => {
          !(step.kind is Action(_)) && step.settings.templates().is_empty()
        }),
      )
    },
    workflow=@test_support.single_job_workflow.replace_all(
      old="echo fixture",
      new="echo value=ready >> $GITHUB_OUTPUT",
    ),
  )
}

///|
async test "Windows providers claim only Windows jobs and reject legacy Linux workers" {
  @test_support.with_repository_test_data((pool, root) => {
    let source =
      #|name: Platforms
      #|on: workflow_dispatch
      #|jobs:
      #|  windows:
      #|    runs-on: [self-hosted, windows, x64]
      #|    steps:
      #|      - run: Write-Output windows
      #|  legacy:
      #|    runs-on: self-hosted
      #|    steps:
      #|      - run: echo linux
    ignore(@test_support.workflow_commit(protocol_repo.git_dir(root), source))
    let c = test_services(pool)
    let admin = @identity.active_user_by_name(pool, "admin")
    let windows = c.runtime.create_provider(
      admin,
      "windows",
      provider_secret,
      ["self-hosted", "windows", "x64"],
      [protocol_repo],
    )
    ignore(
      c.runtime.create_provider(
        admin,
        "linux",
        "c".repeat(64),
        ["self-hosted", "linux", "x64"],
        [protocol_repo],
      ),
    )
    ignore(
      create_run(
        pool,
        root,
        @identity.active_user_by_name(pool, "alice"),
        protocol_repo,
        "pipeline",
        ".github/workflows/build.yml",
      ),
    )
    // Old claim clients omit the OS: retain Linux semantics rather than silently
    // assigning Windows work to an old Linux worker after a provider relabel.
    try c.runtime.claim(provider_secret, claim_request()) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("Legacy Linux worker claimed from a Windows provider")
    }
    let assignment = c.runtime
      .claim(provider_secret, { ..claim_request(), runner_os: Some("windows"), })
      .unwrap()
    assert_eq(assignment.job.id, "windows")
    assert_eq(assignment.job.runs_on, ["self-hosted", "windows", "x64"])
    assert_eq(
      c.runtime
      .claim("c".repeat(64), claim_request(secret="d".repeat(64)))
      .unwrap().job.id,
      "legacy",
    )
    // A Windows worker must never pick up an implicit-Linux job.
    assert_true(
      c.runtime.claim(provider_secret, {
        ..claim_request(id="2", secret="e".repeat(64)),
        runner_os: Some("windows"),
      })
      is None,
    )
    try
      c.runtime.set_provider_labels(admin, windows.id, [
        "self-hosted", "linux", "windows",
      ])
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("Provider accepted conflicting operating systems")
    }
  })
}

///|
async test "macOS claims cannot consume Windows or implicit Linux jobs" {
  @test_support.with_repository_test_data((pool, root) => {
    let source =
      #|on: workflow_dispatch
      #|jobs:
      #|  mac:
      #|    runs-on: [self-hosted, macos, arm64]
      #|    steps: [{run: echo mac}]
      #|  linux:
      #|    runs-on: self-hosted
      #|    steps: [{run: echo linux}]
      #|  windows:
      #|    runs-on: [self-hosted, windows]
      #|    steps: [{run: Write-Output windows}]
    ignore(@test_support.workflow_commit(protocol_repo.git_dir(root), source))
    let c = test_services(pool)
    let admin = @identity.active_user_by_name(pool, "admin")
    ignore(
      c.runtime.create_provider(
        admin,
        "macos",
        provider_secret,
        ["self-hosted", "macos", "arm64"],
        [protocol_repo],
      ),
    )
    ignore(
      create_run(
        pool,
        root,
        @identity.active_user_by_name(pool, "alice"),
        protocol_repo,
        "pipeline",
        ".github/workflows/build.yml",
      ),
    )
    let assignment = c.runtime
      .claim(provider_secret, { ..claim_request(), runner_os: Some("macos"), })
      .unwrap()
    assert_eq(assignment.job.id, "mac")
    assert_true(
      c.runtime.claim(provider_secret, {
        ..claim_request(id="2", secret="e".repeat(64)),
        runner_os: Some("macos"),
      })
      is None,
    )
    try ignore(c.runtime.claim(provider_secret, claim_request())) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("Legacy Linux worker claimed macOS")
    }
  })
}

///|
async test "PostgreSQL serializes competing pipeline claims" {
  with_protocol_fixture((one, pool, _, _, _, clock) => {
    let other_token = "c".repeat(64)
    ignore(
      one.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "second",
        other_token,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    let two = test_services(pool, clock=() => clock.val)
    @async.with_task_group(group => {
      let first = group.spawn(() => {
        one.runtime.claim(provider_secret, claim_request())
      })
      let second = group.spawn(() => {
        two.runtime.claim(other_token, claim_request(secret="d".repeat(64)))
      })
      let first = first.wait()
      let second = second.wait()
      assert_true(
        (first is Some(_) && second is None) ||
        (first is None && second is Some(_)),
      )
      let attempts = @db_test.attempt_count(pool)
      assert_eq(attempts, 1)
    })
  })
}

///|
async test "PostgreSQL runner demand and idle lease checks bypass the write lock" {
  with_protocol_fixture((fixture, pool, _, _, provider, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    @async.with_timeout(4000, () => {
      pool.with_transaction(tx => {
        tx.lock(Schedule(1L))
        assert_eq(fixture.runtime.expire_attempts(), 0)
        let control = fixture.runtime.provider_control(admin, provider.id)
        assert_eq(control.snapshot.queued_jobs, 1)
      })
    })
  })
}

///|
async test "V20 claim refuses legacy versions and insufficient capabilities before leasing" {
  with_protocol_fixture((coordinator, _, _, _, _, _) => {
    let request = claim_request()
    for version in [1, 19, 21] {
      try
        ignore(
          coordinator.runtime.claim(provider_secret, {
            ..request,
            assignment_version: version,
          }),
        )
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted incompatible assignment version")
      }
    }
    assert_true(
      coordinator.runtime.claim(provider_secret, {
        ..request,
        capabilities: ["scripts"],
      })
      is None,
    )
    assert_true(
      coordinator.runtime.claim(provider_secret, request)
      is Some({ version: 20, .. }),
    )
  })
}

///|
async test "PostgreSQL another provider claims queued work while the cursor is busy" {
  with_protocol_fixture((fixture, pool, _, _, provider, _) => {
    let other = "c".repeat(64)
    ignore(
      fixture.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "other",
        other,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    pool.with_transaction(tx => {
      @db_test.hold_provider_and_cursor(tx, provider.id)
      @async.with_timeout(4000, () => {
        assert_true(fixture.runtime.claim(other, claim_request()) is Some(_))
      })
    })
    assert_eq(@db_test.attempt_count(pool), 1)
  })
}

///|
async test "diagnostics interleave with logs and preserve signed Windows failure through completion" {
  with_protocol_fixture((fixture, pool, _, run, _, _) => {
    let c = fixture.runtime
    let id = @runtime.parse_attempt_id(
      c.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    let nonce = "e".repeat(32)
    ignore(c.start(id, attempt_secret, 1, execution_id=nonce))
    let running : @protocol.StepRequest = {
      version: 1,
      step_id: "check",
      report: Running,
    }
    ignore(c.update_step(id, attempt_secret, running))
    let first = log_request(1L, attempt_secret[:32].to_owned())
    ignore(c.append_log(id, attempt_secret, first))
    let code = -2146233082
    let event = {
      ..@protocol.Diagnostic::new(Executor, 1, "script", ProcessExit),
      platform: Some("windows-x64"),
      shell: Some("pwsh"),
      exit_code: Some(code),
    }
    let request : @protocol.DiagnosticRequest = {
      version: 1,
      execution_id: Some(nonce),
      event,
    }
    for
      bad in [
        { ..request, execution_id: Some("f".repeat(32)), },
        { ..request, event: { ..event, source: Worker, }, },
        { ..request, execution_id: None, },
      ] {
      try c.diagnostic(id, attempt_secret, bad) catch {
        @domain.Unauthorized(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted forged diagnostic")
      }
    }
    c.diagnostic(id, attempt_secret, request)
    c.diagnostic(id, attempt_secret, request)
    ignore(c.append_log(id, attempt_secret, first))
    ignore(
      c.append_log(
        id,
        attempt_secret,
        log_request(2L, attempt_secret[32:].to_owned() + "!"),
      ),
    )
    ignore(
      c.update_step(id, attempt_secret, {
        ..running,
        report: Finished(Failure(@protocol.StepExitCode::new(code))),
      }),
    )
    let done = completion(conclusion="failure", last=2L)
    for _ in 0..<2 {
      assert_eq(c.complete(id, attempt_secret, done).conclusion, "failure")
    }
    try c.diagnostic(id, attempt_secret, request) catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("wrote to terminal attempt")
    }
    let actor = @identity.active_user_by_name(pool, "alice")
    assert_eq(
      c.read_steps(actor, protocol_repo, run.number, id)[0].progress.exit_code(),
      code,
    )
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run.number).state
      is Completed(Failure),
    )
    let page = c.read_log_page(actor, protocol_repo, run.number, id)
    assert_eq(page.chunks.length(), 3)
    assert_eq(page.chunks[1].step, "check")
    assert_true(page.chunks[1].text.contains("-2146233082 (0x80131506)"))
    assert_eq(page.chunks[2].text, "***!")
    assert_eq(
      c.read_log_page(
        actor,
        protocol_repo,
        run.number,
        id,
        after=@protocol.parse_decimal(page.chunks[1].id).unwrap(),
      ).chunks.length(),
      1,
    )
  })
}

///|
async test "diagnostics have a separate quota and never renew or revive a running lease" {
  with_protocol_fixture((fixture, pool, _, run, _, clock) => {
    let c = fixture.runtime
    let id = @runtime.parse_attempt_id(
      c.claim(provider_secret, claim_request()).unwrap().attempt_id,
    )
    let nonce = "d".repeat(32)
    let state = c.start(id, attempt_secret, 1, execution_id=nonce)
    ignore(
      c.update_step(id, attempt_secret, {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    let event = @protocol.Diagnostic::new(Executor, 1, "logs", LogLimit)
    let request : @protocol.DiagnosticRequest = {
      version: 1,
      execution_id: Some(nonce),
      event,
    }
    clock.val += 10000L
    for n in 1..<=64 {
      c.diagnostic(id, attempt_secret, {
        ..request,
        event: { ..event, event_id: n, },
      })
    }
    c.diagnostic(id, attempt_secret, request)
    try
      c.diagnostic(id, attempt_secret, {
        ..request,
        event: { ..event, event_id: 65, },
      })
    catch {
      @runtime.LogLimit => ()
      err => raise err
    } noraise {
      _ => fail("accepted 65th diagnostic")
    }
    ignore(c.append_log(id, attempt_secret, log_request(1L, "ordinary")))
    clock.val = @protocol.parse_decimal(state.lease_until_ms).unwrap()
    try c.diagnostic(id, attempt_secret, request) catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired attempt accepted replay")
    }
    assert_eq(c.expire_attempts(), 1)
    let actor = @identity.active_user_by_name(pool, "alice")
    let chunks = c.read_log_page(actor, protocol_repo, run.number, id).chunks
    assert_eq(chunks.length(), 66)
    assert_eq(chunks[64].text, "ordinary")
    assert_eq(chunks[65].step, "check")
    assert_true(chunks[65].text.contains("Job deadline reached"))
    assert_true(chunks[65].text.contains("Last confirmed log sequence: 1"))
  })
}

///|
async test "runner log, step, heartbeat, and complete requests do not reconcile unrelated expired attempts" {
  with_protocol_fixture((coordinator, pool, root, run1, _, clock) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let provider2_token = "c".repeat(64)
    ignore(
      coordinator.runtime.create_provider(
        admin,
        "second-runner",
        provider2_token,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    let run2 = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let claim1 = coordinator.runtime
      .claim(provider_secret, claim_request(id="1", secret=attempt_secret))
      .unwrap()
    let id1 = @runtime.parse_attempt_id(claim1.attempt_id)
    // Start run2 shortly before run1's startup lease expires so run2 stays well within its 1m deadline.
    let lease1 = @protocol.parse_decimal(claim1.lease_until_ms).unwrap()
    clock.val = lease1 - 10000L
    let secret2 = "e".repeat(64)
    let claim2 = coordinator.runtime
      .claim(provider2_token, claim_request(id="2", secret=secret2))
      .unwrap()
    let id2 = @runtime.parse_attempt_id(claim2.attempt_id)
    let _ = coordinator.runtime.start(
      id2,
      secret2,
      1,
      execution_id="f".repeat(32),
    )
    clock.val = lease1 + 1000L

    // Runner 2's hot-path requests succeed and must NOT expire run1's unrelated attempt.
    ignore(coordinator.runtime.heartbeat(id2, secret2, 1))
    ignore(
      coordinator.runtime.append_log(id2, secret2, log_request(1L, "running")),
    )
    ignore(
      coordinator.runtime.update_step(id2, secret2, {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run1.number).state is Running,
    )

    // Meanwhile run1's own expired attempt is still rejected immediately on local lease checks.
    try ignore(coordinator.runtime.heartbeat(id1, attempt_secret, 1)) catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired attempt renewed lease")
    }
    try
      ignore(
        coordinator.runtime.append_log(
          id1,
          attempt_secret,
          log_request(1L, "too late"),
        ),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired attempt appended log")
    }
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run1.number).state is Running,
    )

    // Completing run2 also does not reconcile run1.
    ignore(
      coordinator.runtime.update_step(id2, secret2, {
        version: 1,
        step_id: "check",
        report: Finished(Success),
      }),
    )
    ignore(coordinator.runtime.complete(id2, secret2, completion(last=1L)))
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run2.number).state
      is Completed(Success),
    )
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run1.number).state is Running,
    )

    // Background lease reconciliation finishes run1 once and is idempotent on repeat calls.
    assert_eq(coordinator.runtime.expire_attempts(), 1)
    assert_eq(coordinator.runtime.expire_attempts(), 0)
    assert_true(
      @runtime.get_run(pool, actor, protocol_repo, run1.number).state
      is Completed(Lost),
    )
  })
}
