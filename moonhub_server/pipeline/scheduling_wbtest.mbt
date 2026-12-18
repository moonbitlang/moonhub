///|
async test "workflow concurrency retains a holder replaces pending work and survives coordinator restart" {
  let source = "concurrency: {group: Shared, cancel-in-progress: false}\n" +
    @test_support.single_job_workflow
  with_protocol_fixture(
    (c, pool, root, first, _, clock) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      let id = @protocol.parse_decimal(a.attempt_id).unwrap()
      ignore(c.runtime.start(id, attempt_secret, 1))
      let pending = create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      )
      let latest = create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      )
      assert_true(
        @runtime.get_run(pool, actor, protocol_repo, pending.number).conclusion
        is Some(Cancelled),
      )
      assert_true(
        c.runtime.claim(
          provider_secret,
          claim_request(id="2", secret="c".repeat(64)),
        )
        is None,
      )
      let restarted = test_services(pool, clock=() => clock.val)
      assert_eq(
        restarted.runtime.complete(id, attempt_secret, completion()).conclusion,
        "success",
      )
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, latest.number)[0].state
        is Queued,
      )
      let next = restarted.runtime
        .claim(provider_secret, claim_request(id="3", secret="d".repeat(64)))
        .unwrap()
      assert_eq(next.run_id, latest.id.to_string())
      assert_true(
        @runtime.get_run(pool, actor, protocol_repo, first.number).conclusion
        is Some(Success),
      )
    },
    workflow=source,
  )
}

///|
async test "cancel in progress fences old execution before admitting its successor" {
  let source = "concurrency: {group: '${{ github.workflow }}-${{ github.ref }}', cancel-in-progress: true}\n" +
    @test_support.single_job_workflow
  with_protocol_fixture(
    (c, pool, root, _, _, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      let id = @protocol.parse_decimal(a.attempt_id).unwrap()
      ignore(c.runtime.start(id, attempt_secret, 1))
      let next = create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      )
      assert_true(c.runtime.heartbeat(id, attempt_secret, 1).cancel_requested)
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, next.number)[0].state
        is Waiting,
      )
      assert_true(
        c.runtime.claim(
          provider_secret,
          claim_request(id="2", secret="c".repeat(64)),
        )
        is None,
      )
      assert_eq(
        c.runtime.complete(
          id,
          attempt_secret,
          completion(conclusion="cancelled"),
        ).conclusion,
        "cancelled",
      )
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, next.number)[0].state
        is Queued,
      )
      assert_eq(
        c.runtime
        .claim(provider_secret, claim_request(id="3", secret="d".repeat(64)))
        .unwrap().run_id,
        next.id.to_string(),
      )
    },
    workflow=source,
  )
}

///|
async test "different concurrency groups and non concurrency workflows remain independent" {
  let source = "concurrency: '${{ github.ref }}'\n" +
    @test_support.single_job_workflow
  with_protocol_fixture(
    (c, pool, root, _, _, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let dir = protocol_repo.git_dir(root)
      ignore(
        @gitops.merge_git(dir, [
          "update-ref", "refs/heads/other", "refs/heads/pipeline",
        ]),
      )
      let other = create_run(
        pool, root, actor, protocol_repo, "other", ".github/workflows/build.yml",
      )
      pool.with_client(client => {
        let admitted : Bool = client
          .query_one(
            "SELECT admitted FROM pipeline_run_schedule WHERE run_id=?",
            params=[other.id],
          )
          .get_name("admitted")
        assert_true(admitted)
      })
      ignore(c.runtime.claim(provider_secret, claim_request()))
    },
    workflow=source,
  )
}

///|
let matrix_schedule_workflow : String =
  #|on: workflow_dispatch
  #|jobs:
  #|  build:
  #|    runs-on: [self-hosted, linux]
  #|    strategy:
  #|      max-parallel: 1
  #|      matrix: {target: [native, js, wasm]}
  #|    steps:
  #|      - run: echo '${{ matrix.target }}'
  #|  after:
  #|    needs: build
  #|    runs-on: [self-hosted, linux]
  #|    steps: [{run: echo done}]

///|
async test "matrix max parallel is atomic across providers and needs waits for every instance" {
  with_protocol_fixture(
    (c, pool, _, run, _, _) => {
      let admin = @identity.active_user_by_name(pool, "admin")
      ignore(
        c.runtime.create_provider(
          admin,
          "second",
          "c".repeat(64),
          ["self-hosted", "linux"],
          [protocol_repo],
        ),
      )
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      assert_eq(a.job.matrix.get("target"), Some(Json::string("native")))
      assert_true(
        c.runtime.claim("c".repeat(64), claim_request(secret="d".repeat(64)))
        is None,
      )
      let id = @protocol.parse_decimal(a.attempt_id).unwrap()
      ignore(c.runtime.start(id, attempt_secret, 1))
      ignore(c.runtime.complete(id, attempt_secret, completion()))
      let second = c.runtime
        .claim("c".repeat(64), claim_request(id="2", secret="e".repeat(64)))
        .unwrap()
      assert_eq(second.job.matrix.get("target"), Some(Json::string("js")))
      let id = @protocol.parse_decimal(second.attempt_id).unwrap()
      ignore(c.runtime.start(id, "e".repeat(64), 1))
      ignore(c.runtime.complete(id, "e".repeat(64), completion()))
      let third = c.runtime
        .claim(provider_secret, claim_request(id="3", secret="f".repeat(64)))
        .unwrap()
      assert_eq(third.job.matrix.get("target"), Some(Json::string("wasm")))
      let actor = @identity.active_user_by_name(pool, "alice")
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, run.number)
        .iter()
        .find_first(job => job.job_key == "after")
        .unwrap().state
        is Waiting,
      )
      let id = @protocol.parse_decimal(third.attempt_id).unwrap()
      ignore(c.runtime.start(id, "f".repeat(64), 1))
      ignore(c.runtime.complete(id, "f".repeat(64), completion()))
      assert_eq(
        c.runtime
        .claim(provider_secret, claim_request(id="4", secret="1".repeat(64)))
        .unwrap().job.id,
        "after",
      )
    },
    workflow=matrix_schedule_workflow,
  )
}

///|
async test "matrix fail fast cancels only siblings and failure does not turn into cancellation" {
  for fail_fast in [true, false] {
    let source = matrix_schedule_workflow.replace_all(
        old="max-parallel: 1",
        new="max-parallel: 1\n      fail-fast: " + fail_fast.to_string(),
      ) +
      "\n  unrelated:\n    runs-on: [self-hosted, linux]\n    steps: [{run: echo independent}]\n"
    with_protocol_fixture(
      (c, pool, _, run, _, _) => {
        let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
        let id = @protocol.parse_decimal(a.attempt_id).unwrap()
        ignore(c.runtime.start(id, attempt_secret, 1))
        ignore(
          c.runtime.complete(
            id,
            attempt_secret,
            completion(conclusion="failure"),
          ),
        )
        let actor = @identity.active_user_by_name(pool, "alice")
        let jobs = @runtime.list_jobs(pool, actor, protocol_repo, run.number)
        let siblings = jobs.filter(job => {
          job.job_key.has_prefix("build[") && job.job_key != "build[1]"
        })
        assert_true(
          siblings.all(job => {
            if fail_fast {
              job.conclusion is Some(Cancelled)
            } else {
              job.state is Queued
            }
          }),
        )
        let next = c.runtime
          .claim(provider_secret, claim_request(id="2", secret="c".repeat(64)))
          .unwrap()
        assert_eq(next.job.id, if fail_fast { "unrelated" } else { "build" })
        if fail_fast {
          let id = @protocol.parse_decimal(next.attempt_id).unwrap()
          ignore(c.runtime.start(id, "c".repeat(64), 1))
          ignore(c.runtime.complete(id, "c".repeat(64), completion()))
          assert_true(
            @runtime.get_run(pool, actor, protocol_repo, run.number).conclusion
            is Some(Failure),
          )
        }
      },
      workflow=source,
    )
  }
}

///|
async test "matrix fail fast cancels a running sibling and does not strand group capacity" {
  let source = matrix_schedule_workflow.replace_all(
    old="max-parallel: 1",
    new="max-parallel: 2",
  )
  with_protocol_fixture(
    (c, pool, _, run, _, _) => {
      let admin = @identity.active_user_by_name(pool, "admin")
      ignore(
        c.runtime.create_provider(
          admin,
          "parallel",
          "c".repeat(64),
          ["self-hosted", "linux"],
          [protocol_repo],
        ),
      )
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      let aid = @protocol.parse_decimal(a.attempt_id).unwrap()
      let b = c.runtime
        .claim("c".repeat(64), claim_request(secret="d".repeat(64)))
        .unwrap()
      let bid = @protocol.parse_decimal(b.attempt_id).unwrap()
      ignore(c.runtime.start(aid, attempt_secret, 1))
      ignore(c.runtime.start(bid, "d".repeat(64), 1))
      ignore(
        c.runtime.complete(
          aid,
          attempt_secret,
          completion(conclusion="failure"),
        ),
      )
      assert_true(c.runtime.heartbeat(bid, "d".repeat(64), 1).cancel_requested)
      ignore(
        c.runtime.complete(
          bid,
          "d".repeat(64),
          completion(conclusion="success"),
        ),
      )
      let actor = @identity.active_user_by_name(pool, "alice")
      assert_true(
        @runtime.get_run(pool, actor, protocol_repo, run.number).conclusion
        is Some(Failure),
      )
      assert_true(
        c.runtime.claim(
          provider_secret,
          claim_request(id="2", secret="e".repeat(64)),
        )
        is None,
      )
    },
    workflow=source,
  )
}

///|
async test "PR concurrency ref separates different pull requests from the same source branch" {
  let source = "concurrency: {group: '${{ github.workflow }}-${{ github.ref }}', cancel-in-progress: true}\n" +
    pull_request_workflow
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = protocol_repo.git_dir(root)
      let other_base = @gitops.branch_sha(dir, "master")
      ignore(
        @gitops.merge_git(dir, ["update-ref", "refs/heads/release", other_base]),
      )
      let other = @collaboration.create_merge_request(
        pool, scope, dir, actor, "other target", "", "feature", "release", false,
      )
      poll_merge_checks(pool, root)
      assert_true(run_next_merge_check(pool, root))
      let runs = @runtime.list_runs(pool, actor, protocol_repo)
      assert_eq(runs.length(), 2)
      assert_true(runs.all(run => run.conclusion is None))
      pool.with_client(client => {
        let groups = client.query_all(
          "SELECT group_key,admitted FROM pipeline_run_schedule ORDER BY run_id",
        )
        assert_eq(groups.length(), 2)
        assert_true(groups.all(row => (row.get_name("admitted") : Bool)))
        assert_true(
          (groups[0].get_name("group_key") : String) !=
          (groups[1].get_name("group_key") : String),
        )
      })
      assert_true(other.number != mr.number)
    },
    workflow=source,
    required=false,
  )
}

///|
async test "expired concurrency holders release their persisted group slot" {
  let source = "concurrency: Shared\n" + @test_support.single_job_workflow
  with_protocol_fixture(
    (c, pool, root, _, _, clock) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      ignore(c.runtime.claim(provider_secret, claim_request()))
      let next = create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      )
      assert_true(
        c.runtime.queue_reasons(actor, protocol_repo, next.number).get("build")
        is Some(WaitingConcurrency),
      )
      clock.val += @protocol.lease_ms + 1L
      assert_eq(c.runtime.expire_attempts(), 1)
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, next.number)[0].state
        is Queued,
      )
      let fresh = test_services(pool, clock=() => clock.val)
      assert_eq(
        fresh.runtime
        .claim(provider_secret, claim_request(id="2", secret="c".repeat(64)))
        .unwrap().run_id,
        next.id.to_string(),
      )
    },
    workflow=source,
  )
}

///|
async test "ASG sees the next run after workflow concurrency is released" {
  let source = "concurrency: Shared\n" + @test_support.single_job_workflow
  with_protocol_fixture(
    (c, pool, root, _, _, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let admin = @identity.active_user_by_name(pool, "admin")
      ignore(
        c.runtime.create_provider(
          admin,
          "managed",
          "8".repeat(64),
          ["self-hosted", "linux"],
          [protocol_repo],
        ),
      )
      let base = control_registration(mode="asg")
      let req = {
        ..base,
        schema: base.schema +
        [
          {
            ..base.schema[0],
            name: "execution_mode",
            kind: "choice",
            choices: ["linux-ci"],
          },
        ],
        defaults: { "image": "runner:v1", "execution_mode": "linux-ci" },
      }
      ignore(
        c.runtime.register_runner("8".repeat(64), {
          ..req,
          provider_token: "9".repeat(64),
        }),
      )
      let sync : @protocol.ProviderSyncRequest = {
        environment_protocol: None,
        version: 1,
        controller_id: "first",
        observed_revision: "1",
        applied_revision: "1",
        status: "applied",
        schema: None,
        defaults: None,
      }
      assert_eq(c.runtime.sync_provider("9".repeat(64), sync).queued_jobs, 1)
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      let id = @protocol.parse_decimal(a.attempt_id).unwrap()
      ignore(c.runtime.start(id, attempt_secret, 1))
      let next = create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      )
      ignore(c.runtime.complete(id, attempt_secret, completion()))
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, next.number)[0].state
        is Queued,
      )
      // Simulate an older server stopping between finalization and handoff.
      pool.with_client(client => {
        ignore(
          client.execute(
            "UPDATE pipeline_job SET status='waiting' WHERE run_id=?",
            params=[next.id],
          ),
        )
        ignore(
          client.execute(
            "UPDATE pipeline_concurrency_slot SET admitted=0 WHERE run_id=?",
            params=[next.id],
          ),
        )
      })
      let restarted = test_services(pool)
      assert_eq(
        restarted.runtime.sync_provider("9".repeat(64), sync).queued_jobs,
        1,
      )
      let got = restarted.runtime
        .claim(provider_secret, claim_request(id="3", secret="d".repeat(64)))
        .unwrap()
      assert_eq(got.run_id, next.id.to_string())
    },
    workflow=source,
  )
}

///|
async test "older unrelated runs do not block a newly admitted workflow" {
  let source = "concurrency: Shared\n" + @test_support.single_job_workflow
  with_protocol_fixture(
    (c, pool, root, _, _, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let a = c.runtime.claim(provider_secret, claim_request()).unwrap()
      let id = @protocol.parse_decimal(a.attempt_id).unwrap()
      ignore(c.runtime.start(id, attempt_secret, 1))
      ignore(
        @test_support.workflow_commit(
          protocol_repo.git_dir(root),
          @test_support.single_job_workflow.replace_all(
            old="[self-hosted, linux]",
            new="[self-hosted, windows]",
          ),
        ),
      )
      for _ in 0..<100 {
        ignore(
          create_run(
            pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
          ),
        )
      }
      ignore(@test_support.workflow_commit(protocol_repo.git_dir(root), source))
      let next = create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      )
      ignore(c.runtime.complete(id, attempt_secret, completion()))
      for _ in 0..<3 {
        if c.runtime.claim(
            provider_secret,
            claim_request(id="3", secret="d".repeat(64)),
          )
          is Some(job) {
          assert_eq(job.run_id, next.id.to_string())
          return
        }
      }
      fail(
        "No Linux job was claimed after three polls with 100 older Windows runs",
      )
    },
    workflow=source,
  )
}

///|
async test "PostgreSQL rotates past 99, 100 and 101 older runs across repositories" {
  let windows = @test_support.single_job_workflow.replace_all(
    old="[self-hosted, linux]",
    new="[self-hosted, windows]",
  )
  with_protocol_fixture(
    (c, pool, root, first, _, clock) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let other : @domain.RepoId = { owner: "alice", name: "windows", }
      @repository.create_managed_repository(pool, root, other, "private", false)
      ignore(@test_support.workflow_commit(other.git_dir(root), windows))
      let path = ".github/workflows/build.yml"
      for _ in 0..<98 {
        ignore(create_run(pool, root, actor, other, "pipeline", path))
      }
      ignore(
        @test_support.workflow_commit(
          protocol_repo.git_dir(root),
          @test_support.single_job_workflow,
        ),
      )
      let targets = []
      for _ in 0..<3 {
        targets.push(
          create_run(pool, root, actor, protocol_repo, "pipeline", path),
        )
      }
      // No concurrency slots. Only page reconciliation can make these jobs ready.
      pool.with_client(client => {
        ignore(
          client.execute(
            "UPDATE pipeline_job SET status='waiting' WHERE run_id>=?",
            params=[targets[0].id],
          ),
        )
      })
      assert_eq(
        c.runtime.claim(provider_secret, claim_request()).unwrap().run_id,
        targets[0].id.to_string(),
      )
      for run in targets[1:] {
        assert_true(
          @runtime.list_jobs(pool, actor, protocol_repo, run.number)[0].state
          is Waiting,
        )
      }
      let arrival = create_run(
        pool, root, actor, protocol_repo, "pipeline", path,
      )
      pool.with_client(client => {
        let cursor = client.query_one("SELECT * FROM pipeline_reconciliation")
        assert_eq((cursor.get_name("after_id") : Int64), targets[0].id.0)
        assert_eq((cursor.get_name("upper_id") : Int64), targets[2].id.0)
        ignore(
          client.execute(
            "UPDATE pipeline_job SET status='waiting' WHERE run_id IN (?,?)",
            params=[first.id, arrival.id],
          ),
        )
      })
      let restarted = test_services(pool, clock=() => clock.val)
      // The provider is still busy, but its poll advances the next page.
      assert_true(
        restarted.runtime.claim(
          provider_secret,
          claim_request(id="2", secret="c".repeat(64)),
        )
        is None,
      )
      for run in targets[1:] {
        assert_true(
          @runtime.list_jobs(pool, actor, protocol_repo, run.number)[0].state
          is Queued,
        )
      }
      for run in [first, arrival] {
        assert_true(
          @runtime.list_jobs(pool, actor, protocol_repo, run.number)[0].state
          is Waiting,
        )
      }
      ignore(create_run(pool, root, actor, other, "pipeline", path))
      ignore(
        c.runtime.claim(
          provider_secret,
          claim_request(id="3", secret="d".repeat(64)),
        ),
      )
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, first.number)[0].state
        is Queued,
      )
      assert_true(
        @runtime.list_jobs(pool, actor, protocol_repo, arrival.number)[0].state
        is Waiting,
      )
    },
    workflow=windows,
  )
}

///|
async test "lease worker recovers waiting work after restart without a claim" {
  with_protocol_fixture(
    (_, pool, _, run, _, clock) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      pool.with_client(client => {
        ignore(client.execute("UPDATE pipeline_job SET status='waiting'"))
        ignore(
          client.execute("UPDATE pipeline_concurrency_slot SET admitted=0"),
        )
      })
      @async.with_timeout(10000, () => {
        @async.with_task_group(group => {
          test_services(pool, clock=() => clock.val).runtime.start_lease_worker(
            group,
          )
          while @runtime.list_jobs(pool, actor, protocol_repo, run.number)[0].state
                is Waiting {
            @async.sleep(20)
          }
          assert_true(
            @runtime.list_jobs(pool, actor, protocol_repo, run.number)[0].state
            is Queued,
          )
        })
      })
    },
    workflow="concurrency: shared\n" + @test_support.single_job_workflow,
  )
}

///|
async test "a waiting job takes the released group before a newly unlocked dependency" {
  let source =
    #|on: workflow_dispatch
    #|jobs:
    #|  a:
    #|    concurrency: shared
    #|    runs-on: [self-hosted, linux]
    #|    steps:
    #|      - run: echo a
    #|  b:
    #|    concurrency: shared
    #|    runs-on: [self-hosted, linux]
    #|    steps:
    #|      - run: echo b
    #|  c:
    #|    needs: a
    #|    concurrency: shared
    #|    runs-on: [self-hosted, linux]
    #|    steps:
    #|      - run: echo c
  with_protocol_fixture(
    (c, _, _, _, _, _) => {
      for i, key in ["a", "b", "c"] {
        let secret = ["c", "d", "e"][i].repeat(64)
        let assignment = c.runtime
          .claim(
            provider_secret,
            claim_request(id=(i + 1).to_string(), secret~),
          )
          .unwrap()
        assert_eq(assignment.job.id, key)
        let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
        ignore(c.runtime.start(id, secret, 1))
        ignore(c.runtime.complete(id, secret, completion()))
      }
    },
    workflow=source,
  )
}
