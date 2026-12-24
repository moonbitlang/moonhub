///|
fn control_registration(
  mode~ : String = "tart",
) -> @protocol.RegisterProviderRequest {
  {
    version: 1,
    name: "managed",
    mode,
    provider_token: "b".repeat(64),
    schema: (if mode == "vm" {
      [
        {
          name: "execution_mode",
          title: "Execution mode",
          help: "Linux VM.",
          kind: "choice",
          required: true,
          choices: ["linux-vm"],
          minimum: 0,
          maximum: 0,
        },
      ]
    } else {
      []
    }) +
    [
      {
        name: "image",
        title: "Runner image",
        kind: "text",
        required: true,
        choices: [],
        minimum: 0,
        maximum: 0,
        help: "New tasks only.",
      },
    ],
    defaults: if mode == "vm" {
      { "image": "runner:v1", "execution_mode": "linux-vm" }
    } else {
      { "image": "runner:v1" }
    },
  }
}

///|
async test "managed registration is retry safe and configuration survives restart" {
  @test_support.with_repository_test_data((pool, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let c = test_services(pool)
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [],
    )
    let request = control_registration()
    let first = c.runtime.register_runner("a".repeat(64), request)
    assert_eq(first.id, provider.id.to_string())
    assert_eq(first.config_revision, "1")
    c.runtime.save_provider_config(admin, provider.id, 1L, {
      "image": "runner:v2",
    })
    let retried = c.runtime.register_runner("a".repeat(64), request)
    assert_eq(retried.config_revision, "2")
    assert_eq(retried.config.get("image"), Some("runner:v2"))
    try
      c.runtime.register_runner("a".repeat(64), {
        ..request,
        provider_token: "c".repeat(64),
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("registration credential stole an existing identity")
    }
    try
      c.runtime.save_provider_config(admin, provider.id, 1L, {
        "image": "runner:v3",
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale save overwrote configuration")
    }
    try ignore(c.runtime.claim("a".repeat(64), claim_request())) catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("registration token retained execution permission")
    }
    let cfg = c.runtime.provider_control(admin, provider.id)
    assert_eq(cfg.snapshot.config.get("image"), Some("runner:v2"))
  })
}

///|
async test "controller lease excludes a second manager and acknowledgements are bounded" {
  @test_support.with_repository_test_data((pool, _) => {
    let clock = Ref(1700000000000L)
    let c = test_services(pool, clock=() => clock.val)
    let admin = @identity.active_user_by_name(pool, "admin")
    ignore(
      c.runtime.create_provider(
        admin,
        "managed",
        "a".repeat(64),
        ["self-hosted", "linux"],
        [],
      ),
    )
    ignore(c.runtime.register_runner("a".repeat(64), control_registration()))
    let request : @protocol.ProviderSyncRequest = {
      environment_protocol: None,
      version: 1,
      controller_id: "first",
      observed_revision: "1",
      applied_revision: "1",
      status: "applied",
      schema: None,
      defaults: None,
    }
    ignore(c.runtime.sync_provider("b".repeat(64), request))
    try
      c.runtime.sync_provider("b".repeat(64), {
        ..request,
        controller_id: "second",
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("two managers held the same lease")
    }
    clock.val += 60001L
    ignore(
      c.runtime.sync_provider("b".repeat(64), {
        ..request,
        controller_id: "second",
      }),
    )
    try
      c.runtime.sync_provider("b".repeat(64), {
        ..request,
        controller_id: "second",
        applied_revision: "2",
      })
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("acknowledged future configuration")
    }
  })
}

///|
async test "worker identities share grants but claim independently and drain atomically" {
  @test_support.with_repository_test_data((pool, root) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    ignore(
      @test_support.workflow_commit(
        repo.git_dir(root),
        @test_support.single_job_workflow,
      ),
    )
    let actor = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let c = test_services(pool)
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [repo],
    )
    ignore(c.runtime.register_runner("a".repeat(64), control_registration()))
    ignore(
      c.runtime.sync_provider("b".repeat(64), {
        environment_protocol: None,
        version: 1,
        controller_id: "manager",
        observed_revision: "1",
        applied_revision: "1",
        status: "applied",
        schema: None,
        defaults: None,
      }),
    )
    ignore(
      create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      ),
    )
    ignore(
      create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      ),
    )
    let first = c.runtime.register_worker("b".repeat(64), {
      version: 1,
      key: "one",
      token: "c".repeat(64),
    })
    ignore(
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "two",
        token: "d".repeat(64),
      }),
    )
    let ready : @protocol.WorkerSyncRequest = {
      historical_environment_after: None,
      environment_protocol: None,
      environments: None,
      version: 1,
      state: "ready",
      applied_revision: "1",
    }
    ignore(c.runtime.sync_worker("c".repeat(64), ready))
    ignore(c.runtime.sync_worker("d".repeat(64), ready))
    let claim : @protocol.ClaimRequest = {
      environments: None,
      version: 1,
      runner_os: None,
      assignment_version: 20,
      capabilities: [
        "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
        "secrets", "reports", "containers",
      ],
      request_id: "1".repeat(32),
      attempt_token: "e".repeat(64),
    }
    c.runtime.save_provider_config(admin, provider.id, 1L, {
      "image": "runner:v2",
    })
    assert_true(c.runtime.claim("c".repeat(64), claim) is None)
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, applied_revision: "2", }),
    )
    assert_true(c.runtime.claim("c".repeat(64), claim) is None)
    ignore(
      c.runtime.sync_provider("b".repeat(64), {
        environment_protocol: None,
        version: 1,
        controller_id: "manager",
        observed_revision: "2",
        applied_revision: "2",
        status: "applied",
        schema: None,
        defaults: None,
      }),
    )
    assert_true(
      c.runtime.claim("d".repeat(64), { ..claim, request_id: "0".repeat(32), })
      is None,
    )
    ignore(
      c.runtime.sync_worker("d".repeat(64), { ..ready, applied_revision: "2", }),
    )
    try
      c.runtime.claim("c".repeat(64), {
        ..claim,
        attempt_token: "a".repeat(64),
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("registration credential became an attempt credential")
    }
    let a = c.runtime.claim("c".repeat(64), claim).unwrap()
    assert_eq(
      c.runtime.claim("c".repeat(64), claim).unwrap().attempt_id,
      a.attempt_id,
    )
    let b = c.runtime
      .claim("d".repeat(64), {
        ..claim,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "2".repeat(32),
        attempt_token: "f".repeat(64),
      })
      .unwrap()
    assert_true(a.attempt_id != b.attempt_id)
    try c.runtime.sync_worker("c".repeat(64), ready) catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("worker skipped active task")
    }
    let id = @runtime.parse_attempt_id(a.attempt_id)
    ignore(c.runtime.start(id, "e".repeat(64), 1))
    ignore(
      c.runtime.complete(id, "e".repeat(64), {
        version: 1,
        conclusion: "success",
        last_log_sequence: "0",
        outputs: Map([]),
      }),
    )
    c.runtime.drain_worker(
      "b".repeat(64),
      @protocol.parse_decimal(first.id).unwrap(),
    )
    let drained = c.runtime.sync_worker("c".repeat(64), ready)
    assert_true(drained.draining)
    assert_true(
      c.runtime.claim("c".repeat(64), {
        ..claim,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "3".repeat(32),
        attempt_token: "1".repeat(64),
      })
      is None,
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, state: "drained", }),
    )
    let control = c.runtime.provider_control(admin, provider.id)
    let worker = control.snapshot.workers[0]
    assert_eq(worker.state, "drained")
    assert_eq(worker.active_attempts, 0)
    c.runtime.revoke_provider(admin, provider.id)
    try
      c.runtime.sync_worker("d".repeat(64), { ..ready, state: "busy", })
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("revoked worker still authorized")
    }
  })
}

///|
async test "expired workers are terminal and enrollment retries outlive bounded history" {
  @test_support.with_repository_test_data((pool, _) => {
    let clock = Ref(1700000000000L)
    let c = test_services(pool, clock=() => clock.val)
    let admin = @identity.active_user_by_name(pool, "admin")
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [],
    )
    ignore(c.runtime.register_runner("a".repeat(64), control_registration()))
    try
      c.runtime.register_worker("b".repeat(64), {
        version: 1,
        key: "bad",
        token: "a".repeat(64),
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("registration credential became a worker credential")
    }
    let registration : @protocol.WorkerRegistration = {
      version: 1,
      key: "oldest",
      token: "c".repeat(64),
    }
    let worker = c.runtime.register_worker("b".repeat(64), registration)
    clock.val += 180001L
    let snapshot = c.runtime.sync_provider("b".repeat(64), {
      environment_protocol: None,
      version: 1,
      controller_id: "manager",
      observed_revision: "1",
      applied_revision: "1",
      status: "applied",
      schema: None,
      defaults: None,
    })
    assert_eq(snapshot.workers[0].state, "failed")
    assert_true(snapshot.workers[0].draining)
    try
      c.runtime.sync_worker("c".repeat(64), {
        historical_environment_after: None,
        environment_protocol: None,
        environments: None,
        version: 1,
        state: "ready",
        applied_revision: "1",
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("expired worker resumed task claims")
    }
    for i = 0; i < 101; i = i + 1 {
      ignore(
        @db_test.seed_worker_history(
          pool,
          provider.id,
          "history-" + i.to_string(),
          "test-hash-" + i.to_string(),
        ),
      )
    }
    let control = c.runtime.provider_control(admin, provider.id)
    assert_eq(control.snapshot.workers.length(), 100)
    assert_true(!control.snapshot.workers.any(w => w.key == "oldest"))
    let retry = c.runtime.register_worker("b".repeat(64), registration)
    assert_eq(retry.id, worker.id)
    assert_eq(retry.state, "failed")
  })
}

///|
async test "controller schema extension preserves configuration and requires the current lease" {
  let legacy_json =
    #|{"version":1,"controller_id":"manager","observed_revision":"2","applied_revision":"2","status":"applied"}
  let legacy : @protocol.ProviderSyncRequest = @json.from_json(
    @json.parse(legacy_json),
  )
  assert_true(legacy.schema is None)
  assert_true(legacy.defaults is None)
  @test_support.with_repository_test_data((pool, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let c = test_services(pool)
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [],
    )
    let registration = control_registration()
    ignore(c.runtime.register_runner("a".repeat(64), registration))
    c.runtime.save_provider_config(admin, provider.id, 1L, {
      "image": "runner:saved",
    })
    ignore(c.runtime.sync_provider("b".repeat(64), legacy))
    let standby : @protocol.ConfigField = {
      name: "standby_workers",
      title: "Standby workers",
      kind: "integer",
      required: true,
      choices: [],
      minimum: 0,
      maximum: 20,
      help: "Idle capacity.",
    }
    let update = {
      ..legacy,
      schema: Some([registration.schema[0], standby]),
      defaults: Some({ "image": "runner:default", "standby_workers": "0" }),
    }
    try
      c.runtime.sync_provider("b".repeat(64), {
        ..update,
        controller_id: "other",
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ =>
        fail("another controller changed the schema while the lease was held")
    }
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.schema.length(),
      1,
    )
    let upgraded = c.runtime.sync_provider("b".repeat(64), update)
    assert_eq(upgraded.config_revision, "3")
    assert_eq(upgraded.config.get("image"), Some("runner:saved"))
    assert_eq(upgraded.config.get("standby_workers"), Some("0"))
    let control = c.runtime.provider_control(admin, provider.id)
    assert_eq(control.status, "pending")
    assert_eq(control.applied_revision, 2L)
    assert_eq(
      c.runtime.sync_provider("b".repeat(64), update).config_revision,
      "3",
    )
    c.runtime.save_provider_config(admin, provider.id, 3L, {
      "image": "runner:saved",
      "standby_workers": "2",
    })
    let applied = c.runtime.sync_provider("b".repeat(64), {
      ..update,
      observed_revision: "4",
      applied_revision: "4",
    })
    assert_eq(applied.config_revision, "4")
    assert_eq(applied.config.get("standby_workers"), Some("2"))
    assert_eq(c.runtime.provider_control(admin, provider.id).status, "applied")
    let changed = { ..registration.schema[0], title: "Changed existing field", }
    try
      c.runtime.sync_provider("b".repeat(64), {
        ..update,
        schema: Some([changed, standby]),
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("changed an existing schema field")
    }
    try
      c.runtime.sync_provider("b".repeat(64), {
        ..update,
        schema: Some(registration.schema),
        defaults: Some(registration.defaults),
      })
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("removed an existing schema field")
    }
    try
      c.runtime.sync_provider("b".repeat(64), { ..update, defaults: None, })
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted schema without defaults")
    }
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.config_revision,
      "4",
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.config.get(
        "image",
      ),
      Some("runner:saved"),
    )
  })
}

///|
async test "Linux VM ASG controller retires obsolete task image and launch template settings" {
  @test_support.with_repository_test_data((pool, _) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let runtime = test_services(pool).runtime
    let provider = runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [],
    )
    let base = control_registration(mode="asg")
    let execution_mode : @protocol.ConfigField = {
      ..base.schema[0],
      name: "execution_mode",
      title: "Execution mode",
      kind: "choice",
      choices: ["linux-ci"],
    }
    let runner_image : @protocol.ConfigField = {
      ..base.schema[0],
      name: "runner_image",
      title: "Runner image",
    }
    let cpus : @protocol.ConfigField = {
      ..base.schema[0],
      name: "cpus",
      title: "CPU limit per task",
      kind: "integer",
      minimum: 1,
      maximum: 256,
    }
    let memory : @protocol.ConfigField = {
      ..base.schema[0],
      name: "memory_mib",
      title: "Memory limit per task (MiB)",
      kind: "integer",
      minimum: 256,
      maximum: 1048576,
    }
    let instance_type : @protocol.ConfigField = {
      ..base.schema[0],
      name: "instance_type",
      title: "Instance type",
      kind: "choice",
      choices: ["m6a.large"],
    }
    let template_version : @protocol.ConfigField = {
      ..base.schema[0],
      name: "template_version",
      title: "Launch template version",
      kind: "integer",
      minimum: 1,
      maximum: 1000000,
    }
    let legacy_config : Map[String, String] = {
      "runner_image": "ci:previous",
      "cpus": "2",
      "memory_mib": "4096",
      "execution_mode": "linux-ci",
      "instance_type": "m6a.large",
      "template_version": "6",
    }
    ignore(
      runtime.register_runner("a".repeat(64), {
        ..base,
        schema: [
          runner_image, cpus, memory, execution_mode, instance_type, template_version,
        ],
        defaults: legacy_config,
      }),
    )
    runtime.save_provider_config(admin, provider.id, 1L, legacy_config)
    let sync : @protocol.ProviderSyncRequest = {
      environment_protocol: None,
      version: 1,
      controller_id: "manager",
      observed_revision: "2",
      applied_revision: "2",
      status: "applied",
      schema: Some([cpus, memory, execution_mode, instance_type]),
      defaults: Some({
        "execution_mode": "linux-ci",
        "cpus": "2",
        "memory_mib": "4096",
        "instance_type": "m6a.large",
      }),
    }
    let upgraded = runtime.sync_provider("b".repeat(64), sync)
    assert_eq(upgraded.config_revision, "3")
    assert_eq(upgraded.config.get("template_version"), None)
    assert_eq(upgraded.config.get("runner_image"), None)
    assert_eq(upgraded.config.get("execution_mode"), Some("linux-ci"))
    assert_eq(upgraded.schema.length(), 4)
    assert_eq(runtime.provider_control(admin, provider.id).status, "pending")
  })
}

///|
async test "prepared VM workers acknowledge drain only after explicit cleanup" {
  @test_support.with_repository_test_data((pool, _) => {
    let c = test_services(pool)
    let admin = @identity.active_user_by_name(pool, "admin")
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "macos", "arm64"],
      [],
    )
    ignore(
      c.runtime.register_runner("a".repeat(64), {
        ..control_registration(mode="tart"),
      }),
    )
    let worker = c.runtime.register_worker("b".repeat(64), {
      version: 1,
      key: "mac",
      token: "c".repeat(64),
    })
    let ready : @protocol.WorkerSyncRequest = {
      historical_environment_after: None,
      environment_protocol: None,
      environments: None,
      version: 1,
      state: "ready",
      applied_revision: "1",
    }
    ignore(c.runtime.sync_worker("c".repeat(64), ready))
    c.runtime.drain_worker(
      "b".repeat(64),
      @protocol.parse_decimal(worker.id).unwrap(),
    )
    assert_true(c.runtime.sync_worker("c".repeat(64), ready).draining)
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.workers[0].state,
      "ready",
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, state: "starting", }),
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.workers[0].state,
      "starting",
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, state: "drained", }),
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.workers[0].state,
      "drained",
    )
  })
}

///|
async test "Windows prepared workspaces require explicit drain acknowledgement" {
  @test_support.with_repository_test_data((pool, _) => {
    let c = test_services(pool)
    let admin = @identity.active_user_by_name(pool, "admin")
    let provider = c.runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "windows", "x64"],
      [],
    )
    ignore(c.runtime.register_runner("a".repeat(64), control_registration()))
    let worker = c.runtime.register_worker("b".repeat(64), {
      version: 1,
      key: "windows",
      token: "c".repeat(64),
    })
    let ready : @protocol.WorkerSyncRequest = {
      historical_environment_after: None,
      environment_protocol: None,
      environments: None,
      version: 1,
      state: "ready",
      applied_revision: "1",
    }
    ignore(c.runtime.sync_worker("c".repeat(64), ready))
    c.runtime.drain_worker(
      "b".repeat(64),
      @protocol.parse_decimal(worker.id).unwrap(),
    )
    // A ready request can be in flight while the controller requests drain.
    // The worker still owns its prepared workspace until it observes the reply.
    assert_true(c.runtime.sync_worker("c".repeat(64), ready).draining)
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.workers[0].state,
      "ready",
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, state: "starting", }),
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.workers[0].state,
      "starting",
    )
    ignore(
      c.runtime.sync_worker("c".repeat(64), { ..ready, state: "drained", }),
    )
    assert_eq(
      c.runtime.provider_control(admin, provider.id).snapshot.workers[0].state,
      "drained",
    )
  })
}

///|
async test "ASG claims honor a lower worker limit while active jobs finish" {
  @test_support.with_repository_test_data((pool, root) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let actor = @identity.active_user_by_name(pool, "alice")
    let runtime = test_services(pool).runtime
    let provider = runtime.create_provider(
      admin,
      "managed",
      "a".repeat(64),
      ["self-hosted", "linux"],
      [protocol_repo],
    )
    let registration = control_registration(mode="asg")
    let config = {
      "image": "runner:v1",
      "execution_mode": "linux-ci",
      "max_workers": "2",
    }
    ignore(
      runtime.register_runner("a".repeat(64), {
        ..registration,
        defaults: config,
        schema: registration.schema +
        [
          {
            ..registration.schema[0],
            name: "execution_mode",
            kind: "choice",
            choices: ["linux-ci"],
          },
          {
            ..registration.schema[0],
            name: "max_workers",
            kind: "integer",
            minimum: 1,
            maximum: 20,
          },
        ],
      }),
    )
    let token = registration.provider_token
    let sync : @protocol.ProviderSyncRequest = {
      version: 1,
      controller_id: "manager",
      observed_revision: "1",
      applied_revision: "1",
      status: "applied",
      schema: None,
      defaults: None,
      environment_protocol: None,
    }
    ignore(runtime.sync_provider(token, sync))
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        @test_support.single_job_workflow,
      ),
    )
    for _ in 0..<3 {
      ignore(
        create_run(
          pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
        ),
      )
    }
    let ready : @protocol.WorkerSyncRequest = {
      historical_environment_after: None,
      environment_protocol: None,
      version: 1,
      state: "ready",
      applied_revision: "1",
      environments: None,
    }
    let worker_tokens = ["c".repeat(64), "d".repeat(64), "e".repeat(64)]
    let worker_ids = [
      for index, worker_token in worker_tokens => {
        let worker = runtime.register_worker(token, {
          version: 1,
          key: "worker-" + index.to_string(),
          token: worker_token,
        })
        let id = @protocol.parse_decimal(worker.id).unwrap()
        runtime.arm_ci_worker(token, sync.controller_id, id, 1L)
        ignore(runtime.sync_worker(worker_token, ready))
        id
      }
    ]
    let first = claim_request(id="1", secret="1".repeat(64))
    let second = claim_request(id="2", secret="2".repeat(64))
    let waiting = claim_request(id="3", secret="3".repeat(64))
    let first_attempt = runtime.claim(worker_tokens[0], first).unwrap()
    let second_attempt = runtime.claim(worker_tokens[1], second).unwrap()
    assert_true(runtime.claim(worker_tokens[2], waiting) is None)

    config["max_workers"] = "1"
    runtime.save_provider_config(admin, provider.id, 1L, config)
    ignore(
      runtime.sync_provider(token, {
        ..sync,
        observed_revision: "2",
        applied_revision: "2",
      }),
    )
    runtime.arm_ci_worker(token, sync.controller_id, worker_ids[2], 2L)
    ignore(
      runtime.sync_worker(worker_tokens[2], { ..ready, applied_revision: "2", }),
    )
    assert_true(runtime.claim(worker_tokens[2], waiting) is None)
    assert_eq(
      runtime.claim(worker_tokens[0], first).unwrap().attempt_id,
      first_attempt.attempt_id,
    )

    let first_id = @runtime.parse_attempt_id(first_attempt.attempt_id)
    ignore(runtime.start(first_id, first.attempt_token, 1))
    ignore(runtime.complete(first_id, first.attempt_token, completion()))
    assert_true(runtime.claim(worker_tokens[2], waiting) is None)
    let second_id = @runtime.parse_attempt_id(second_attempt.attempt_id)
    ignore(runtime.start(second_id, second.attempt_token, 1))
    ignore(runtime.complete(second_id, second.attempt_token, completion()))
    assert_true(runtime.claim(worker_tokens[2], waiting) is Some(_))
  })
}
