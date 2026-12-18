///|
async test "single-use CI claims require the outside controller and remain consumed across restart" {
  @test_support.with_repository_test_data((pool, root) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        @test_support.single_job_workflow.replace_all(
          old="    steps:",
          new="    container: debian:bookworm\n    steps:",
        ),
      ),
    )
    let c = test_services(pool)
    let p = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [protocol_repo],
    )
    let original = control_registration(mode="asg")
    let schema = original.schema.copy()
    schema.push({
      name: "execution_mode",
      title: "Execution",
      kind: "choice",
      required: true,
      choices: ["linux-ci"],
      minimum: 0,
      maximum: 0,
      help: "Single-use.",
    })
    let config = { "image": "runner:v1", "execution_mode": "linux-ci" }
    ignore(
      c.runtime.register_runner("a".repeat(64), {
        ..original,
        schema,
        defaults: config,
      }),
    )
    let sync : @protocol.ProviderSyncRequest = {
      environment_protocol: None,
      version: 1,
      controller_id: "manager",
      observed_revision: "1",
      applied_revision: "1",
      status: "applied",
      schema: None,
      defaults: None,
    }
    ignore(c.runtime.sync_provider("b".repeat(64), sync))
    for _ in 0..<2 {
      ignore(
        create_run(
          pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
        ),
      )
    }
    let registration : @protocol.WorkerRegistration = {
      version: 1,
      key: "i-ci",
      token: "c".repeat(64),
    }
    let w = c.runtime.register_worker("b".repeat(64), registration)
    let wid = @protocol.parse_decimal(w.id).unwrap()
    let ready : @protocol.WorkerSyncRequest = {
      historical_environment_after: None,
      environment_protocol: None,
      environments: None,
      version: 1,
      state: "ready",
      applied_revision: "1",
    }
    let claim = claim_request(secret="d".repeat(64))
    assert_eq(
      c.runtime.sync_worker("c".repeat(64), ready).isolation_revision,
      Some("0"),
    )
    assert_true(c.runtime.claim("c".repeat(64), claim) is None)
    try c.runtime.arm_ci_worker("c".repeat(64), "manager", wid, 1L) catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("worker authorized its own isolation")
    }
    try c.runtime.arm_ci_worker("b".repeat(64), "stale", wid, 1L) catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale controller armed worker")
    }
    c.runtime.arm_ci_worker("b".repeat(64), "manager", wid, 1L)
    c.runtime.save_provider_config(admin, p.id, 1L, config)
    ignore(
      c.runtime.sync_provider("b".repeat(64), {
        ..sync,
        observed_revision: "2",
        applied_revision: "2",
      }),
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, applied_revision: "2", }),
    )
    assert_true(c.runtime.claim("c".repeat(64), claim) is None)
    c.runtime.arm_ci_worker("b".repeat(64), "manager", wid, 2L)
    let assignment = c.runtime.claim("c".repeat(64), claim).unwrap()
    assert_eq(assignment.version, @protocol.report_assignment_version)
    assert_true(
      assignment.job.context.container_plan
      is Some({ job: Some({ image: "debian:bookworm", .. }), .. }),
    )
    assert_eq(
      c.runtime.claim("c".repeat(64), claim).unwrap().attempt_id,
      assignment.attempt_id,
    )
    let busy = c.runtime.sync_worker("c".repeat(64), {
      ..ready,
      state: "busy",
      applied_revision: "2",
    })
    assert_true(busy.draining)
    let id = @protocol.parse_decimal(assignment.attempt_id).unwrap()
    ignore(c.runtime.start(id, "d".repeat(64), 1))
    ignore(c.runtime.complete(id, "d".repeat(64), completion()))
    ignore(c.runtime.register_worker("b".repeat(64), registration))
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, applied_revision: "2", }),
    )
    assert_true(
      c.runtime.claim(
        "c".repeat(64),
        claim_request(id="2", secret="e".repeat(64)),
      )
      is None,
    )
    try c.runtime.arm_ci_worker("b".repeat(64), "manager", wid, 2L) catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("consumed worker was rearmed")
    }
  })
}
