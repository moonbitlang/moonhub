///|
async test "scheduled snapshots are opt in use UTC default branch and deduplicate a minute" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let source =
      #|name: Release
      #|run-name: "Release ${{ github.event_name == 'schedule' && 'daily' || inputs.version }} by @${{ github.actor }}"
      #|on:
      #|  schedule:
      #|    - cron: '0 6 * * *'
      #|  workflow_dispatch:
      #|    inputs:
      #|      version: {type: string, required: true}
      #|permissions: {contents: write, actions: read}
      #|jobs:
      #|  publish:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - run: echo release
    let sha = @test_support.workflow_commit(protocol_repo.git_dir(root), source)
    pool.with_client(c => {
      ignore(
        c.execute("UPDATE repository SET default_branch='pipeline' WHERE id=1"),
      )
    })
    let when = 1794463200000L
    run_due_schedules(pool, root, now_ms=when)
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
    set_scheduled_runs(pool, actor, protocol_repo, true, now_ms=when)
    run_due_schedules(pool, root, now_ms=when)
    run_due_schedules(pool, root, now_ms=when)
    let runs = @runtime.list_runs(pool, actor, protocol_repo)
    assert_eq(runs.length(), 1)
    assert_eq(runs[0].commit_sha, sha)
    assert_eq(runs[0].context.unwrap().event_name, "schedule")
    assert_eq(runs[0].display_title, "Release daily by @alice")
    pool.with_client(c => {
      ignore(c.execute("UPDATE pipeline_schedule_config SET polled_minute=-1"))
    })
    run_due_schedules(pool, root, now_ms=when)
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    let manual = create_run(
      pool,
      root,
      actor,
      protocol_repo,
      "pipeline",
      ".github/workflows/build.yml",
      inputs={ "version": "1.2.3" },
    )
    assert_eq(manual.display_title, "Release 1.2.3 by @alice")
    set_scheduled_runs(pool, actor, protocol_repo, false)
    run_due_schedules(pool, root, now_ms=when + 86400000L)
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 2)
  })
}

///|
async test "scheduled repository batches pick up the due minute after rollover" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let source =
      #|on:
      #|  schedule:
      #|    - cron: '0 6 * * *'
      #|    - cron: '0 7 * * *'
      #|      timezone: Invalid/MoonHubTestZone
      #|jobs:
      #|  build:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - run: echo due
    let when = 1794463200000L
    ignore(@test_support.workflow_commit(protocol_repo.git_dir(root), source))
    for i in 0..<20 {
      let repo : @domain.RepoId = { owner: "alice", name: "batch-\{i}", }
      @repository.create_managed_repository(pool, root, repo, "private", false)
      ignore(
        @test_support.workflow_commit(
          repo.git_dir(root),
          @test_support.single_job_workflow,
        ),
      )
      set_scheduled_runs(pool, alice, repo, true, now_ms=when - 60000L)
    }
    set_scheduled_runs(pool, alice, protocol_repo, true, now_ms=when)
    pool.with_client(c => {
      ignore(c.execute("UPDATE repository SET default_branch='pipeline'"))
    })
    run_due_schedules(pool, root, now_ms=when)
    assert_true(@runtime.list_runs(pool, alice, protocol_repo).is_empty())
    run_due_schedules(pool, root, now_ms=when + 60000L)
    run_due_schedules(pool, root, now_ms=when + 120000L)
    let ticks = pool.with_client(c => {
      c
      .query_all("SELECT minute FROM pipeline_schedule_tick")
      .map(row => (row.get_name("minute") : Int64))
    })
    assert_eq(ticks, [when / 60000L])
    assert_eq(@runtime.list_runs(pool, alice, protocol_repo).length(), 1)
    assert_false(scheduled_runs_status(pool, alice, protocol_repo).1.is_empty())
  })
}

///|
async test "a scheduled tick cannot dispatch to a replacement repository after transfer" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    set_scheduled_runs(pool, alice, protocol_repo, true)
    let stale = @runtime.require_run_author(pool, alice, protocol_repo)
    let target = @repository.transfer_repository(
      pool,
      root,
      alice,
      protocol_repo,
      stale.id,
      3L,
      protocol_repo.path(),
    )
    @repository.create_managed_repository(
      pool, root, protocol_repo, "private", false,
    )
    set_scheduled_runs(pool, alice, protocol_repo, true)
    let workflow = ".github/workflows/build.yml"
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        sample_workflow,
      ),
    )
    try
      create_run_event(
        pool,
        root,
        alice,
        stale,
        "pipeline",
        workflow,
        scheduled_minute=123L,
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("repository has changed"))
      err => raise err
    } noraise {
      _ => fail("dispatched a stale schedule against a replacement repository")
    }
    assert_true(@runtime.list_runs(pool, alice, protocol_repo).is_empty())
    assert_true(@runtime.list_runs(pool, alice, target).is_empty())
  })
}

///|
async test "job API grants are repository permission event and live attempt bound" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let source =
      #|on: workflow_dispatch
      #|permissions: {contents: write, actions: read}
      #|jobs:
      #|  publish:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - run: echo release
    ignore(@test_support.workflow_commit(protocol_repo.git_dir(root), source))
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let c = test_services(pool)
    ignore(
      c.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "release",
        provider_secret,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    let claimed = c.runtime.claim(provider_secret, claim_request()).unwrap()
    assert_eq(claimed.version, @protocol.report_assignment_version)
    let id = @protocol.parse_decimal(claimed.attempt_id).unwrap()
    ignore(c.runtime.start(id, attempt_secret, 1, execution_id="e".repeat(32)))
    let grant = c.runtime.api_runtime(id, attempt_secret, {
      version: 1,
      execution_id: "e".repeat(32),
    })
    assert_eq(
      c.runtime.authenticate_job_api(
        grant.token,
        protocol_repo,
        "contents:write",
      ).id,
      actor.id,
    )
    assert_eq(
      c.runtime.authenticate_job_api(grant.token, protocol_repo, "actions:read").id,
      actor.id,
    )
    try
      ignore(
        c.runtime.authenticate_job_api(
          grant.token,
          { owner: "other", name: "repo", },
          "contents:write",
        ),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("cross repository job token accepted")
    }
    c.runtime.cancel_run(actor, protocol_repo, run.number)
    try
      ignore(
        c.runtime.authenticate_job_api(
          grant.token,
          protocol_repo,
          "contents:write",
        ),
      )
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("cancelled job retained release write")
    }
  })
}

///|
async test "explicit contents read grants release reads without publication or legacy scope expansion" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let source = "permissions: {contents: read}\n" + sample_workflow
    ignore(@test_support.workflow_commit(protocol_repo.git_dir(root), source))
    ignore(
      create_run(
        pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
      ),
    )
    let c = test_services(pool)
    ignore(
      c.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "reader",
        provider_secret,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    let assignment = c.runtime.claim(provider_secret, claim_request()).unwrap()
    assert_eq(assignment.version, @protocol.report_assignment_version)
    let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
    ignore(c.runtime.start(id, attempt_secret, 1, execution_id="e".repeat(32)))
    let grant = c.runtime.api_runtime(id, attempt_secret, {
      version: 1,
      execution_id: "e".repeat(32),
    })
    assert_eq(
      c.runtime.authenticate_job_api(
        grant.token,
        protocol_repo,
        "contents:read",
      ).id,
      actor.id,
    )
    try
      ignore(
        c.runtime.authenticate_job_api(
          grant.token,
          protocol_repo,
          "contents:write",
        ),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("read-only job could publish")
    }
  })
}
