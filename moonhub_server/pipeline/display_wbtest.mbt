///|
async test "step display timing is server owned, idempotent, and closes on cancellation" {
  with_protocol_fixture((services, pool, _, run, _, clock) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = "b".repeat(64)
    let assignment = services.runtime
      .claim(provider_secret, {
        version: 1,
        runner_os: Some("linux"),
        environments: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "c".repeat(32),
        attempt_token: token,
      })
      .unwrap()
    let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
    ignore(services.runtime.start(id, token, 1, execution_id="e".repeat(32)))
    let pending = services.runtime.read_display(
      actor,
      protocol_repo,
      run.number,
    )
    assert_eq(pending.jobs[0].steps[0].started_at_ms, None)
    assert_eq(pending.jobs[0].steps[0].finished_at_ms, None)
    let request : @protocol.StepRequest = {
      version: 1,
      step_id: "check",
      state: "running",
      exit_code: 0,
    }
    let started = clock.val
    ignore(services.runtime.update_step(id, token, request))
    clock.val += 1000L
    ignore(services.runtime.update_step(id, token, request))
    let running = services.runtime.read_display(
      actor,
      protocol_repo,
      run.number,
    )
    assert_eq(running.jobs[0].steps[0].started_at_ms, Some(started))
    assert_eq(running.jobs[0].steps[0].finished_at_ms, None)
    services.runtime.cancel_run(actor, protocol_repo, run.number)
    clock.val += 1000L
    ignore(
      services.runtime.update_step(id, token, {
        ..request,
        state: "cancelled",
        exit_code: -1,
      }),
    )
    ignore(
      services.runtime.complete(id, token, {
        ..completion(),
        conclusion: "cancelled",
      }),
    )
    let ended = services.runtime.read_display(actor, protocol_repo, run.number)
    assert_eq(ended.jobs[0].steps[0].state, "cancelled")
    assert_eq(ended.jobs[0].steps[0].started_at_ms, Some(started))
    assert_eq(ended.jobs[0].steps[0].finished_at_ms, Some(clock.val))
    assert_eq(ended.jobs[0].finished_at_ms, Some(clock.val))
    assert_eq(ended.finished_at_ms, Some(clock.val))
  })
}

///|
async test "completed step retries keep timing and historical NULLs remain unknown" {
  with_protocol_fixture((services, pool, _, run, _, clock) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = "b".repeat(64)
    let assignment = services.runtime
      .claim(provider_secret, {
        version: 1,
        runner_os: Some("linux"),
        environments: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "c".repeat(32),
        attempt_token: token,
      })
      .unwrap()
    let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
    ignore(services.runtime.start(id, token, 1, execution_id="e".repeat(32)))
    let request : @protocol.StepRequest = {
      version: 1,
      step_id: "check",
      state: "running",
      exit_code: 0,
    }
    let started = clock.val
    ignore(services.runtime.update_step(id, token, request))
    clock.val += 2500L
    let finished = clock.val
    ignore(
      services.runtime.update_step(id, token, { ..request, state: "success", }),
    )
    clock.val += 1000L
    ignore(
      services.runtime.update_step(id, token, { ..request, state: "success", }),
    )
    let display = services.runtime.read_display(
      actor,
      protocol_repo,
      run.number,
    )
    assert_eq(display.jobs[0].steps[0].started_at_ms, Some(started))
    assert_eq(display.jobs[0].steps[0].finished_at_ms, Some(finished))
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE pipeline_step SET started_at_ms=NULL,finished_at_ms=NULL WHERE attempt_id=?",
          params=[id],
        ),
      )
    })
    let historical = services.runtime.read_display(
      actor,
      protocol_repo,
      run.number,
    )
    assert_eq(historical.jobs[0].steps[0].started_at_ms, None)
    assert_eq(historical.jobs[0].steps[0].finished_at_ms, None)
  })
}

///|
async test "timeout and lost attempts close step timing without inventing pending start times" {
  for timeout in [false, true] {
    with_protocol_fixture((services, pool, _, run, _, clock) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let assignment = services.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
      ignore(
        services.runtime.start(
          id,
          attempt_secret,
          1,
          execution_id="e".repeat(32),
        ),
      )
      ignore(
        services.runtime.update_step(id, attempt_secret, {
          version: 1,
          step_id: "check",
          state: "running",
          exit_code: 0,
        }),
      )
      pool.with_client(client => {
        ignore(
          client.execute(
            "UPDATE pipeline_job_attempt SET lease_until_ms=?,deadline_ms=? WHERE id=?",
            params=[
              clock.val + 2000L,
              clock.val + (if timeout { 1000L } else { 3000L }),
              id,
            ],
          ),
        )
      })
      clock.val += 2000L
      assert_eq(services.runtime.expire_attempts(), 1)
      let display = services.runtime.read_display(
        actor,
        protocol_repo,
        run.number,
      )
      assert_eq(
        display.jobs[0].steps[0].state,
        if timeout {
          "timed_out"
        } else {
          "lost"
        },
      )
      assert_eq(display.jobs[0].steps[0].finished_at_ms, Some(clock.val))
      assert_eq(display.jobs[0].finished_at_ms, Some(clock.val))
      assert_eq(display.finished_at_ms, Some(clock.val))
    })
  }
}

///|
async test "display uses saved dynamic matrix names, step names, order and dependencies" {
  with_protocol_fixture(
    (services, pool, _, run, _, clock) => {
      let producer = services.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      ignore(
        complete_output_job(services, producer, attempt_secret, {
          "matrix": dynamic_schedule_rows,
        }),
      )
      let restarted = test_services(pool, clock=() => clock.val)
      let actor = @identity.active_user_by_name(pool, "alice")
      let display = restarted.runtime.read_display(
        actor,
        protocol_repo,
        run.number,
      )
      let jobs = @runtime.list_jobs(pool, actor, protocol_repo, run.number)
      let stable_id = jobs
      .iter()
      .find_first(job => job.job_key == "build[1]")
      .unwrap().id.to_string()
      let edge_id = jobs
      .iter()
      .find_first(job => job.job_key == "build[2]")
      .unwrap().id.to_string()
      let stable = display.jobs
        .iter()
        .find_first(job => job.id == stable_id)
        .unwrap()
      let edge = display.jobs
        .iter()
        .find_first(job => job.id == edge_id)
        .unwrap()
      assert_true(stable.name.contains("stable"))
      assert_true(edge.name.contains("edge"))
      assert_eq(stable.steps[0].name, "Check target")
      assert_eq(edge.steps[0].name, "Check target")
      assert_eq(stable.steps[0].ordinal, 0)
      assert_eq(stable.needs, [display.jobs[0].id])
    },
    workflow=dynamic_schedule_workflow.replace(
      old="steps: [{run: 'echo ${{ matrix.target }}'}]",
      new="steps: [{name: 'Check target', run: 'echo ${{ matrix.target }}'}]",
    ),
  ) catch {
    @domain.BadRequest(message~) => fail(message)
    err => raise err
  }
}
