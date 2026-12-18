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
    set_scheduled_runs(pool, root, actor, protocol_repo, true, now_ms=when)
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
      inputs=Some(@dispatch.DispatchInputs::decode({ "version": "1.2.3" })),
    )
    assert_eq(manual.display_title, "Release 1.2.3 by @alice")
    set_scheduled_runs(pool, root, actor, protocol_repo, false)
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
      set_scheduled_runs(pool, root, alice, repo, true, now_ms=when - 60000L)
    }
    pool.with_client(c => {
      ignore(c.execute("UPDATE repository SET default_branch='pipeline'"))
    })
    set_scheduled_runs(pool, root, alice, protocol_repo, true, now_ms=when)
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
    set_scheduled_runs(pool, root, alice, protocol_repo, true)
    let stale = @runtime.require_run_author(pool, alice, protocol_repo)
    let target = @repository.transfer_repository(
      pool,
      root,
      alice,
      protocol_repo,
      stale.id.0,
      3L,
      protocol_repo.path(),
    )
    @repository.create_managed_repository(
      pool, root, protocol_repo, "private", false,
    )
    set_scheduled_runs(pool, root, alice, protocol_repo, true)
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
    assert_eq(claimed.version, @protocol.assignment_version)
    let id = @runtime.parse_attempt_id(claimed.attempt_id)
    ignore(c.runtime.start(id, attempt_secret, 1, execution_id="e".repeat(32)))
    let grant = c.runtime.api_runtime(id, attempt_secret, {
      version: 1,
      execution_id: "e".repeat(32),
    })
    assert_eq(
      c.runtime.authenticate_job_api(grant.token, protocol_repo, ContentsWrite).id,
      actor.id,
    )
    assert_eq(
      c.runtime.authenticate_job_api(grant.token, protocol_repo, ActionsRead).id,
      actor.id,
    )
    assert_eq(
      c.runtime.authenticate_job_api(grant.token, protocol_repo, GitWrite).id,
      actor.id,
    )
    try
      ignore(
        c.runtime.authenticate_job_api(grant.token, protocol_repo, ChecksWrite),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("job token without checks permission accepted")
    }
    try
      ignore(
        c.runtime.authenticate_job_api(
          grant.token,
          { owner: "other", name: "repo", },
          ContentsWrite,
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
          ContentsWrite,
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
    assert_eq(assignment.version, @protocol.assignment_version)
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(c.runtime.start(id, attempt_secret, 1, execution_id="e".repeat(32)))
    let grant = c.runtime.api_runtime(id, attempt_secret, {
      version: 1,
      execution_id: "e".repeat(32),
    })
    assert_eq(
      c.runtime.authenticate_job_api(grant.token, protocol_repo, ContentsRead).id,
      actor.id,
    )
    try
      ignore(
        c.runtime.authenticate_job_api(
          grant.token,
          protocol_repo,
          ContentsWrite,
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

///|
let daily_workflow =
  #|on:
  #|  schedule:
  #|    - cron: '0 6 * * *'
  #|jobs:
  #|  build:
  #|    runs-on: [self-hosted, linux]
  #|    steps:
  #|      - run: echo due

///|
let daily_due = 1794463200000L

///|
async fn with_failed_scan(
  f : async (@database.Database, String, @domain.CurrentUser) -> Unit,
  source~ : String = daily_workflow,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(@test_support.workflow_commit(protocol_repo.git_dir(root), source))
    pool.with_client(c => {
      ignore(
        c.execute("UPDATE repository SET default_branch='pipeline' WHERE id=1"),
      )
    })
    set_scheduled_runs(pool, root, actor, protocol_repo, true, now_ms=daily_due)
    run_due_schedules(pool, root + "/unavailable", now_ms=daily_due)
    let error = scheduled_runs_status(pool, actor, protocol_repo).1
    assert_false(error.is_empty())
    assert_false(error.contains(root))
    f(pool, root, actor)
  })
}

///|
async test "schedule retries after temporary repository unavailability" {
  with_failed_scan((pool, root, actor) => {
    run_due_schedules(pool, root, now_ms=daily_due + 15000L)
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    run_due_schedules(pool, root, now_ms=daily_due + 60000L)
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    assert_true(scheduled_runs_status(pool, actor, protocol_repo).1.is_empty())
  })
}

///|
async test "PostgreSQL restart recovers the failed minute but skips the downtime gap" {
  with_failed_scan(
    (pool, root, actor) => {
      let start = daily_due / 60000L + 4L
      run_due_schedules(pool, root, started_minute=start, now_ms=start * 60000L)
      let ticks = pool.with_client(c => {
        c
        .query_all("SELECT minute FROM pipeline_schedule_tick ORDER BY minute")
        .map(row => (row.get_name("minute") : Int64))
      })
      assert_eq(ticks, [start - 4L, start])
      assert_true(
        scheduled_runs_status(pool, actor, protocol_repo).1.is_empty(),
      )
    },
    source=daily_workflow.replace(old="0 6", new="* 6"),
  )
}

///|
async test "expired schedule failure survives idle scans until a later due success" {
  with_failed_scan((pool, root, actor) => {
    let error = scheduled_runs_status(pool, actor, protocol_repo).1
    for offset in [300000L, 360000L] {
      run_due_schedules(pool, root, now_ms=daily_due + offset)
      assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
      assert_eq(scheduled_runs_status(pool, actor, protocol_repo).1, error)
    }
    assert_true(
      pool.with_client(c => {
        c.query_all("SELECT minute FROM pipeline_schedule_retry").is_empty()
      }),
    )
    run_due_schedules(pool, root, now_ms=daily_due + 86400000L)
    assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    assert_true(scheduled_runs_status(pool, actor, protocol_repo).1.is_empty())
  })
}

///|
async test "schedule retries respect revoked access and reconfiguration" {
  with_failed_scan((pool, root, actor) => {
    pool.with_client(c => {
      ignore(
        c.execute(
          "UPDATE team_member SET role='member' WHERE team_id=1 AND user_id=?",
          params=[actor.id],
        ),
      )
    })
    run_due_schedules(pool, root, now_ms=daily_due + 60000L)
    pool.with_client(c => {
      assert_true(
        c.query_all("SELECT * FROM pipeline_schedule_tick").is_empty(),
      )
      ignore(
        c.execute(
          "UPDATE team_member SET role='owner' WHERE team_id=1 AND user_id=?",
          params=[actor.id],
        ),
      )
    })
    set_scheduled_runs(
      pool,
      root,
      actor,
      protocol_repo,
      false,
      now_ms=daily_due + 60000L,
    )
    assert_true(scheduled_runs_status(pool, actor, protocol_repo).1.is_empty())
    run_due_schedules(pool, root, now_ms=daily_due + 75000L)
    set_scheduled_runs(
      pool,
      root,
      actor,
      protocol_repo,
      true,
      now_ms=daily_due + 90000L,
    )
    run_due_schedules(pool, root, now_ms=daily_due + 90000L)
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
  })
}

///|
async test "schedule retries load current triggers on the current default branch" {
  with_failed_scan((pool, root, actor) => {
    let dir = protocol_repo.git_dir(root)
    let sha = @test_support.workflow_commit(dir, daily_workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/changed", sha]))
    ignore(@test_support.workflow_commit(dir, daily_workflow))
    pool.with_client(c => {
      ignore(
        c.execute("UPDATE repository SET default_branch='changed' WHERE id=1"),
      )
    })
    run_due_schedules(pool, root, now_ms=daily_due + 60000L)
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
  })
}

///|
async test "PostgreSQL concurrent schedule retries preserve successful ticks after a partial scan" {
  let partial = daily_workflow.replace(
    old="jobs:",
    new="    - cron: '0 7 * * *'\n      timezone: Invalid/MoonHubTestZone\njobs:",
  )
  with_failed_scan(
    (pool, root, actor) => {
      run_due_schedules(pool, root, now_ms=daily_due + 15000L)
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
      assert_false(
        scheduled_runs_status(pool, actor, protocol_repo).1.is_empty(),
      )
      ignore(
        @test_support.workflow_commit(
          protocol_repo.git_dir(root),
          daily_workflow,
        ),
      )
      @async.with_task_group(group => {
        let one = group.spawn(() => {
          run_due_schedules(pool, root, now_ms=daily_due + 60000L)
        })
        run_due_schedules(pool, root, now_ms=daily_due + 60000L)
        one.wait()
      })
      run_due_schedules(pool, root, now_ms=daily_due + 75000L)
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
      assert_true(
        scheduled_runs_status(pool, actor, protocol_repo).1.is_empty(),
      )
    },
    source=partial,
  )
}

///|
async test "PostgreSQL only retries the failed tick when another minute commits" {
  with_failed_scan(
    (pool, root, actor) => {
      let minute = daily_due / 60000L
      pool.with_client(c => {
        c.batch_execute(
          "ALTER TABLE pipeline_schedule_tick ADD CONSTRAINT fail_one CHECK (minute<>\{minute})",
        )
      })
      run_due_schedules(pool, root, now_ms=daily_due + 60000L)
      pool.with_client(c => {
        assert_eq(
          (
            c
            .query_one("SELECT minute FROM pipeline_schedule_tick")
            .get_name("minute") : Int64),
          minute + 1L,
        )
        assert_eq(
          (
            c
            .query_one("SELECT minute FROM pipeline_schedule_retry")
            .get_name("minute") : Int64),
          minute,
        )
        c.batch_execute(
          "ALTER TABLE pipeline_schedule_tick DROP CONSTRAINT fail_one",
        )
      })
      run_due_schedules(pool, root, now_ms=daily_due + 75000L)
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 2)
      assert_true(
        scheduled_runs_status(pool, actor, protocol_repo).1.is_empty(),
      )
    },
    source=daily_workflow.replace(old="0 6", new="* 6"),
  )
}

///|
async test "saving enabled schedules retains the retry and uses updated steps" {
  with_failed_scan((pool, root, actor) => {
    let error = scheduled_runs_status(pool, actor, protocol_repo).1
    let sha = @test_support.workflow_commit(
      protocol_repo.git_dir(root),
      daily_workflow
      .replace(old="echo due", new="echo changed")
      .replace(old="jobs:", new="      timezone: UTC\njobs:"),
    )
    set_scheduled_runs(
      pool,
      root,
      actor,
      protocol_repo,
      true,
      now_ms=daily_due + 60000L,
    )
    assert_eq(scheduled_runs_status(pool, actor, protocol_repo).1, error)
    pool.with_client(c => {
      let row = c.query_one(
        "SELECT scan_revision,polled_minute FROM pipeline_schedule_config",
      )
      assert_eq((row.get_name("scan_revision") : Int64), 1L)
      assert_eq((row.get_name("polled_minute") : Int64), daily_due / 60000L)
    })
    run_due_schedules(pool, root, now_ms=daily_due + 60000L)
    run_due_schedules(pool, root, now_ms=daily_due + 75000L)
    let runs = @runtime.list_runs(pool, actor, protocol_repo)
    assert_eq(runs.length(), 1)
    assert_eq(runs[0].commit_sha, sha)
  })
}

///|
async test "changing schedule manager discards pending minutes" {
  with_failed_scan((pool, root, actor) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    set_scheduled_runs(
      pool,
      root,
      admin,
      protocol_repo,
      true,
      now_ms=daily_due + 60000L,
    )
    run_due_schedules(pool, root, now_ms=daily_due + 60000L)
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
    assert_true(scheduled_runs_status(pool, admin, protocol_repo).1.is_empty())
  })
}

///|
async test "a new matching cron timezone or path cannot recover an old minute" {
  for
    source in [
      daily_workflow.replace(old="0 6", new="0 *"),
      daily_workflow.replace(old="jobs:", new="      timezone: Etc/UTC\njobs:"),
    ] {
    with_failed_scan((pool, root, actor) => {
      let dir = protocol_repo.git_dir(root)
      ignore(
        filter_test_commit(dir, "", "pipeline", [
          (".github/workflows/build.yml", source),
          (".github/workflows/new.yml", daily_workflow),
        ]),
      )
      run_due_schedules(pool, root, now_ms=daily_due + 60000L)
      assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
    })
  }
}

///|
async test "only unchanged matching rules recover their original minutes" {
  let source = daily_workflow.replace(
    old="jobs:",
    new="    - cron: '1 6 * * *'\njobs:",
  )
  with_failed_scan(
    (pool, root, actor) => {
      run_due_schedules(pool, root + "/missing", now_ms=daily_due + 60000L)
      let sha = @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        source.replace(old="1 6", new="1 *"),
      )
      run_due_schedules(pool, root, now_ms=daily_due + 120000L)
      let runs = @runtime.list_runs(pool, actor, protocol_repo)
      assert_eq(runs.length(), 1)
      assert_eq(runs[0].commit_sha, sha)
      pool.with_client(c => {
        assert_eq(
          (
            c
            .query_one("SELECT minute FROM pipeline_schedule_tick")
            .get_name("minute") : Int64),
          daily_due / 60000L,
        )
      })
    },
    source~,
  )
}

///|
async test "unknown schedule history skips missed ticks while current rules run" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        daily_workflow.replace(old="0 6", new="* 6"),
      ),
    )
    pool.with_client(c => {
      ignore(
        c.execute("UPDATE repository SET default_branch='pipeline' WHERE id=1"),
      )
    })
    set_scheduled_runs(
      pool,
      root + "/missing",
      actor,
      protocol_repo,
      true,
      now_ms=daily_due,
    )
    run_due_schedules(pool, root + "/missing", now_ms=daily_due)
    run_due_schedules(pool, root, now_ms=daily_due + 120000L)
    pool.with_client(c => {
      assert_eq(
        (
          c
          .query_one("SELECT minute FROM pipeline_schedule_tick")
          .get_name("minute") : Int64),
        daily_due / 60000L + 2L,
      )
    })
    assert_false(scheduled_runs_status(pool, actor, protocol_repo).1.is_empty())
    set_scheduled_runs(
      pool,
      root,
      actor,
      protocol_repo,
      true,
      now_ms=daily_due + 120000L,
    )
    assert_true(scheduled_runs_status(pool, actor, protocol_repo).1.is_empty())
  })
}

///|
async test "delayed polling respects a confirmed empty baseline" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let dir = protocol_repo.git_dir(root)
    ignore(
      @test_support.workflow_commit(dir, @test_support.single_job_workflow),
    )
    pool.with_client(c => {
      ignore(
        c.execute("UPDATE repository SET default_branch='pipeline' WHERE id=1"),
      )
    })
    set_scheduled_runs(pool, root, actor, protocol_repo, true, now_ms=daily_due)
    ignore(@test_support.workflow_commit(dir, daily_workflow))
    set_scheduled_runs(
      pool,
      root,
      actor,
      protocol_repo,
      true,
      now_ms=daily_due + 60000L,
    )
    run_due_schedules(pool, root, now_ms=daily_due + 60000L)
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
    assert_true(scheduled_runs_status(pool, actor, protocol_repo).1.is_empty())
  })
}

///|
async test "partial parsing retains prior rules only for unreadable workflows" {
  with_failed_scan((pool, root, actor) => {
    let dir = protocol_repo.git_dir(root)
    let path = ".github/workflows/build.yml"
    let other = ".github/workflows/other.yml"
    ignore(
      filter_test_commit(dir, "", "pipeline", [
        (path, "on: ["),
        (other, @test_support.single_job_workflow),
      ]),
    )
    run_due_schedules(pool, root, now_ms=daily_due + 60000L)
    ignore(
      filter_test_commit(dir, "", "pipeline", [
        (path, daily_workflow),
        (other, daily_workflow),
      ]),
    )
    run_due_schedules(pool, root, now_ms=daily_due + 120000L)
    let runs = @runtime.list_runs(pool, actor, protocol_repo)
    assert_eq(runs.length(), 1)
    assert_eq(runs[0].workflow_path, path)
  })
}

///|
async test "locked schedule snapshot rejects another rule matching the same minute" {
  with_failed_scan((pool, root, actor) => {
    let path = ".github/workflows/build.yml"
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        daily_workflow.replace(old="0 6", new="0 *"),
      ),
    )
    let scope = @runtime.require_run_author(pool, actor, protocol_repo)
    try
      create_run_event(
        pool,
        root,
        actor,
        scope,
        "pipeline",
        path,
        scheduled_minute=daily_due / 60000L,
        schedule_revision=1L,
        schedule_rules=[{ path, cron: "0 6 * * *", timezone: "UTC", }],
      )
    catch {
      @domain.BadRequest(message~) =>
        assert_true(message.contains("schedule changed"))
      err => raise err
    } noraise {
      _ => fail("a newly matching rule replaced the scanned rule")
    }
    assert_true(@runtime.list_runs(pool, actor, protocol_repo).is_empty())
  })
}
