///|
async test "run finish records cancellation after an hour waiting and survives retries and reruns" {
  with_protocol_fixture(
    (services, pool, root, run, _, clock) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      clock.val += 10000L
      let started = clock.val
      let assignment = services.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      ignore(complete_output_job(services, assignment, attempt_secret, Map([])))
      let previous_finish = services.runtime.read_display(
        actor,
        protocol_repo,
        run.number,
      ).jobs[0].finished_at_ms.unwrap()
      clock.val += 3600000L
      let waiting = services.runtime.read_display(
        actor,
        protocol_repo,
        run.number,
      )
      assert_eq(waiting.started_at_ms, Some(started))
      assert_eq(waiting.finished_at_ms, None)
      assert_false(waiting.completed)
      services.runtime.cancel_run(actor, protocol_repo, run.number)
      let finished = clock.val
      let ended = services.runtime.read_display(
        actor,
        protocol_repo,
        run.number,
      )
      assert_eq(ended.finished_at_ms, Some(finished))
      assert_true(finished >= previous_finish + 3600000L)
      assert_true(
        ended.finished_at_ms.unwrap() - started >= waiting.now_ms - started,
      )
      clock.val += 10000L
      services.runtime.cancel_run(actor, protocol_repo, run.number)
      ignore(
        services.runtime.complete(
          @protocol.parse_decimal(assignment.attempt_id).unwrap(),
          attempt_secret,
          completion(),
        ),
      )
      ignore(
        services.runtime.claim(
          provider_secret,
          claim_request(id="2", secret="c".repeat(64)),
        ),
      )
      assert_eq(
        services.runtime.read_display(actor, protocol_repo, run.number).finished_at_ms,
        Some(finished),
      )
      let rerun = rerun_run(pool, root, actor, protocol_repo, run.number)
      let fresh = services.runtime.read_display(
        actor,
        protocol_repo,
        rerun.number,
      )
      assert_eq(fresh.started_at_ms, None)
      assert_eq(fresh.finished_at_ms, None)
      services.runtime.cancel_run(actor, protocol_repo, rerun.number)
      assert_eq(
        services.runtime.read_display(actor, protocol_repo, rerun.number).finished_at_ms,
        Some(clock.val),
      )
      assert_eq(
        services.runtime.read_display(actor, protocol_repo, run.number).finished_at_ms,
        Some(finished),
      )
      // Legacy completed runs must never inherit an attempt or updated_at time.
      pool.with_client(client => {
        ignore(
          client.execute(
            "UPDATE pipeline_run SET finished_at_ms=NULL WHERE id=?",
            params=[run.id],
          ),
        )
      })
      services.runtime.cancel_run(actor, protocol_repo, run.number)
      assert_eq(
        services.runtime.read_display(actor, protocol_repo, run.number).finished_at_ms,
        None,
      )
    },
    workflow=dag_workflow,
  )
}

///|
async test "deployment rejection records the run terminal clock after approval wait" {
  with_deployment_fixture((services, pool, _, run, clock) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(
      complete_output_job(
        services,
        services.runtime.claim(provider_secret, claim_request()).unwrap(),
        attempt_secret,
        Map([]),
      ),
    )
    ignore(
      complete_output_job(
        services,
        services.runtime
        .claim(provider_secret, claim_request(id="2", secret="c".repeat(64)))
        .unwrap(),
        "c".repeat(64),
        Map([]),
      ),
    )
    let pending = @runtime.job_deployments(
        pool,
        actor,
        protocol_repo,
        run.number,
      )
      .iter()
      .find_first(d => d.state == "pending")
      .unwrap()
    clock.val += 3600000L
    services.runtime.review_deployment(
      actor,
      protocol_repo,
      run.number,
      pending.job_id,
      pending.environment_id,
      pending.policy_version,
      "rejected",
    )
    let finished = clock.val
    let display = services.runtime.read_display(
      actor,
      protocol_repo,
      run.number,
    )
    assert_true(display.completed)
    assert_eq(display.finished_at_ms, Some(finished))
    clock.val += 1000L
    services.runtime.review_deployment(
      actor,
      protocol_repo,
      run.number,
      pending.job_id,
      pending.environment_id,
      pending.policy_version,
      "rejected",
    )
    assert_eq(
      services.runtime.read_display(actor, protocol_repo, run.number).finished_at_ms,
      Some(finished),
    )
  })
}
