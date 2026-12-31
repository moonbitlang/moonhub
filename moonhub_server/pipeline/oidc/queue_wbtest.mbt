///|
struct SigningFixture {
  now : Ref[Int64]
  runtime : @runtime.Coordinator
  oidc : Service
}

///|
async fn with_signing_fixture(
  f : async (SigningFixture, @database.Database, @runtime.Run) -> Unit,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let path = root + "/oidc.json"
    @test_support.create_oidc_config(path, "https://issuer.example")
    let issuer = OidcIssuer::load(path)
    let now = Ref(1700000000000L)
    let clock = () => now.val
    let runtime = @runtime.Coordinator::new(pool, clock~)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, actor, repo)
    ignore(
      runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "oidc",
        provider_secret,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let source = @test_support.single_job_workflow +
      "\npermissions:\n  id-token: write\n"
    let definition = @workflow.parse(source)
    let run = pool.with_transaction(tx => {
      @runtime.insert_run_snapshot(
        tx,
        Initial(Manual(Map([])), {
          repository_id: scope.id,
          actor_id: actor.id,
          workflow_path: ".github/workflows/build.yml",
          workflow_name: "OIDC",
          branch: "pipeline",
          sha: "a".repeat(40),
          pin: "refs/moonhub/pipelines/test",
          source,
          definition,
          repository: "alice/demo",
        }),
      )
    })
    f(
      { now, runtime, oidc: Service::new(pool, oidc=issuer, clock~), },
      pool,
      run,
    )
  })
}

///|
async test "OIDC fences cancellation while signing is queued" {
  with_signing_fixture((c, pool, run) => {
    let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
    let id = @runtime.parse_attempt_id(a.attempt_id)
    ignore(c.runtime.start(id, attempt_secret, 1, execution_id="e".repeat(32)))
    let grant = c.oidc.oidc_runtime(id, attempt_secret, {
      version: 1,
      execution_id: "e".repeat(32),
    })
    let issuer = c.oidc.oidc.unwrap()
    for _ in 0..<4 {
      issuer.signing.acquire()
    }
    @async.with_task_group(group => {
      let queued = @async.Semaphore(1, initial_value=0)
      let waiting = group.spawn(() => {
        try
          ignore(
            c.oidc.issue_oidc_token(
              id,
              grant.token,
              "",
              on_queue=() => queued.release(),
              claims => issuer.sign(claims),
            ),
          )
        catch {
          @domain.Unauthorized(_) => ()
          err => raise err
        } noraise {
          _ => fail("issued after queued cancellation")
        }
      })
      @async.with_timeout(4000, () => queued.acquire())
      ignore(@db_test.request_cancellation(pool, run.id))
      for _ in 0..<4 {
        issuer.signing.release()
      }
      waiting.wait()
      assert_eq(@db_test.oidc_request_sum(pool, id), 0L)
    })
  })
}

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
async fn[A, B] ordered_oidc_writes(
  pool : @database.Database,
  hold : async (@database.DbTransaction) -> Unit,
  first : async () -> A,
  second : async () -> B,
  before_second? : async (@database.DbTransaction) -> Unit,
  while_blocked? : async () -> Unit,
) -> (A, B) {
  let mut result = None
  @async.with_task_group(group => {
    let (one, two) = pool.with_transaction(tx => {
      hold(tx)
      @async.with_timeout(4000, () => {
        let one = group.spawn(first)
        while @db_test.blocked_writers(tx) < 1L {
          @async.pause()
        }
        if before_second is Some(check) {
          check(tx)
        }
        let two = group.spawn(second)
        while @db_test.blocked_writers(tx) < 2L {
          @async.pause()
        }
        if while_blocked is Some(check) {
          check()
        }
        (one, two)
      })
    })
    result = Some((one.wait(), two.wait()))
  })
  result.unwrap()
}

///|
fn oidc_completion() -> @protocol.CompleteRequest {
  {
    version: 1,
    conclusion: "failure",
    last_log_sequence: "0",
    outputs: Map([]),
  }
}

///|
async test "PostgreSQL OIDC grants, token budget, completion and signing race serialize per attempt" {
  let multi_job_workflow =
    #|on: workflow_dispatch
    #|permissions:
    #|  id-token: write
    #|jobs:
    #|  first:
    #|    runs-on: [self-hosted, linux]
    #|    steps: [{run: echo first}]
    #|  second:
    #|    runs-on: [self-hosted, linux]
    #|    steps: [{run: echo second}]
  @test_support.with_repository_test_data((pool, root) => {
    let path = root + "/oidc.json"
    @test_support.create_oidc_config(path, "https://issuer.example")
    let issuer = OidcIssuer::load(path)
    let now = 1700000000000L
    let clock = () => now
    let runtime = @runtime.Coordinator::new(pool, clock~)
    let oidc = Service::new(pool, oidc=issuer, clock~)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let actor = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let scope = @repository.repository_scope(pool, actor, repo)
    let provider2 = "c".repeat(64)
    ignore(
      runtime.create_provider(
        admin,
        "oidc-1",
        provider_secret,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    ignore(
      runtime.create_provider(
        admin,
        "oidc-2",
        provider2,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let definition = @workflow.parse(multi_job_workflow)
    ignore(
      pool.with_transaction(tx => {
        @runtime.insert_run_snapshot(
          tx,
          Initial(Manual(Map([])), {
            repository_id: scope.id,
            actor_id: actor.id,
            workflow_path: ".github/workflows/build.yml",
            workflow_name: "OIDC",
            branch: "pipeline",
            sha: "a".repeat(40),
            pin: "refs/moonhub/pipelines/test",
            source: multi_job_workflow,
            definition,
            repository: "alice/demo",
          }),
        )
      }),
    )
    let lease2 = "d".repeat(64)
    let a = runtime.claim(provider_secret, claim_request(id="1")).unwrap()
    let b = runtime
      .claim(provider2, claim_request(id="2", secret=lease2))
      .unwrap()
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let other = @runtime.parse_attempt_id(b.attempt_id)
    let request : @protocol.ExecutionRequest = {
      version: 1,
      execution_id: "e".repeat(32),
    }
    ignore(
      runtime.start(id, attempt_secret, 1, execution_id=request.execution_id),
    )
    ignore(runtime.start(other, lease2, 1, execution_id=request.execution_id))

    // Issue two live grants, seed 124 active + 1 expired grant to leave 1 slot out of 128.
    let grant1 = oidc.oidc_runtime(id, attempt_secret, request)
    let grant2 = oidc.oidc_runtime(id, attempt_secret, request)
    @db_test.seed_oidc_grants(
      pool,
      id,
      request.execution_id,
      now + 3600000L,
      124,
    )
    @db_test.seed_oidc_grants(pool, id, request.execution_id, now - 1000L, 1)
    let issue_result = async fn() -> Bool {
      try {
        ignore(oidc.oidc_runtime(id, attempt_secret, request))
        true
      } catch {
        @domain.BadRequest(_) => false
        err => raise err
      }
    }
    let (one, two) = ordered_oidc_writes(
      pool,
      tx => @db_test.hold_attempt(tx, id),
      issue_result,
      issue_result,
      while_blocked=() => {
        ignore(oidc.oidc_runtime(other, lease2, request))
        assert_eq(@db_test.oidc_grant_count(pool, other), 1L)
      },
    )
    assert_true(one != two)
    assert_eq(@db_test.oidc_grant_count(pool, id), 128L)

    // Leave 1 token request out of 256 and race two different OIDC credentials on the same attempt.
    assert_eq(
      @db_test.set_oidc_requests(pool, @identity.hash_token(grant1.token), 255L),
      1,
    )
    let request_token = async fn(token : String) -> Bool {
      try {
        ignore(oidc.oidc_token(id, token, ""))
        true
      } catch {
        @domain.BadRequest(_) => false
        err => raise err
      }
    }
    let (t1, t2) = ordered_oidc_writes(
      pool,
      tx => @db_test.hold_attempt(tx, id),
      () => request_token(grant1.token),
      () => request_token(grant2.token),
    )
    assert_true(t1 != t2)
    assert_eq(@db_test.oidc_request_sum(pool, id), 256L)
  })
  for mode in ["complete-first", "issue-first"] {
    with_signing_fixture((c, pool, _) => {
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let request : @protocol.ExecutionRequest = {
        version: 1,
        execution_id: "e".repeat(32),
      }
      ignore(
        c.runtime.start(
          id,
          attempt_secret,
          1,
          execution_id=request.execution_id,
        ),
      )
      let complete = () => {
        c.runtime.complete(id, attempt_secret, oidc_completion())
      }
      if mode == "complete-first" {
        ignore(
          ordered_oidc_writes(
            pool,
            tx => @db_test.hold_attempt(tx, id),
            complete,
            () => {
              try
                ignore(c.oidc.oidc_runtime(id, attempt_secret, request))
              catch {
                @domain.Unauthorized(_) => ()
                err => raise err
              } noraise {
                _ => fail("completed attempt issued OIDC grant")
              }
            },
          ),
        )
        assert_eq(@db_test.oidc_grant_count(pool, id), 0L)
        assert_eq(@db_test.secret_delivery_count(pool), 0)
      } else {
        let (issued, _) = ordered_oidc_writes(
          pool,
          tx => @db_test.hold_attempt(tx, id),
          () => c.oidc.oidc_runtime(id, attempt_secret, request),
          complete,
        )
        assert_true(!issued.token.is_empty())
        assert_eq(@db_test.oidc_grant_count(pool, id), 0L)
        assert_eq(@db_test.secret_delivery_count(pool), 0)
      }
    })
  }
  // Completion during OIDC signing must discard the JWT and never write secret delivery after cleanup.
  with_signing_fixture((c, pool, _) => {
    let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let exec = "f".repeat(32)
    ignore(c.runtime.start(id, attempt_secret, 1, execution_id=exec))
    let grant = c.oidc.oidc_runtime(id, attempt_secret, {
      version: 1,
      execution_id: exec,
    })
    let issuer = c.oidc.oidc.unwrap()
    try
      ignore(
        c.oidc.issue_oidc_token(id, grant.token, "", claims => {
          let jwt = issuer.sign(claims)
          ignore(c.runtime.complete(id, attempt_secret, oidc_completion()))
          jwt
        }),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("issued OIDC JWT after attempt completed during signing")
    }
    assert_eq(@db_test.oidc_grant_count(pool, id), 0L)
    assert_eq(@db_test.secret_delivery_count(pool), 0)
  })
}

///|
async test "PostgreSQL OIDC completion waits for signed JWT masking" {
  with_signing_fixture((c, pool, _) => {
    let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let exec = "e".repeat(32)
    ignore(c.runtime.start(id, attempt_secret, 1, execution_id=exec))
    let grant = c.oidc.oidc_runtime(id, attempt_secret, {
      version: 1,
      execution_id: exec,
    })
    ignore(
      ordered_oidc_writes(
        pool,
        @db_test.hold_secret_delivery,
        () => c.oidc.oidc_token(id, grant.token, ""),
        () => c.runtime.complete(id, attempt_secret, oidc_completion()),
        before_second=tx => assert_true(@db_test.attempt_is_locked(tx, id)),
      ),
    )
    assert_eq(@db_test.oidc_grant_count(pool, id), 0L)
    assert_eq(@db_test.secret_delivery_count(pool), 0)
  })
}

///|
async test "PostgreSQL OIDC preserves charges on signing failure, cancellation and grant or JWT expiry" {
  for mode in ["failure", "cancel", "grant", "expire"] {
    with_signing_fixture((c, pool, run) => {
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      let id = @runtime.parse_attempt_id(a.attempt_id)
      let exec = "e".repeat(32)
      ignore(c.runtime.start(id, attempt_secret, 1, execution_id=exec))
      // Keep both the lease and grant live past the five-minute JWT lifetime.
      assert_eq(
        @db_test.expire_attempt_lease(
          pool,
          c.now.val + 600000L,
          c.now.val + 3600000L,
          id,
        ),
        1,
      )
      let grant = c.oidc.oidc_runtime(id, attempt_secret, {
        version: 1,
        execution_id: exec,
      })
      let issuer = c.oidc.oidc.unwrap()
      try
        ignore(
          c.oidc.issue_oidc_token(id, grant.token, "", claims => {
            if mode == "failure" {
              raise @domain.BadRequest(message="OIDC signing failed")
            }
            let jwt = issuer.sign(claims)
            match mode {
              "cancel" => ignore(@db_test.request_cancellation(pool, run.id))
              "grant" =>
                assert_eq(
                  @db_test.expire_oidc_grant(
                    pool,
                    @identity.hash_token(grant.token),
                    c.now.val,
                  ),
                  1,
                )
              _ => c.now.val += 300000L
            }
            jwt
          }),
        )
      catch {
        @domain.BadRequest(_) if mode == "failure" => ()
        @domain.Unauthorized(_) if mode != "failure" => ()
        err => raise err
      } noraise {
        _ => fail("returned an invalid JWT")
      }
      assert_eq(@db_test.oidc_request_sum(pool, id), 1L)
      assert_eq(@db_test.secret_delivery_count(pool), 1)
      if mode == "expire" {
        // The same credential and execution can still issue a fresh token.
        ignore(c.oidc.oidc_token(id, grant.token, ""))
      }
    })
  }
}
