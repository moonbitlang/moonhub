///|
test "wire state uses explicit string fields and scalar conclusions" {
  let state : LeaseState = {
    version: 1,
    execution_id: "",
    attempt_id: "42",
    state: "running",
    lease_until_ms: "60000",
    server_time_ms: "0",
    deadline_ms: "60000",
    cancel_requested: false,
    log_sequence: "1",
    conclusion: "",
  }
  let json = ToJson::to_json(state)
  assert_true(
    json
    is {
      "attempt_id": String("42"),
      "deadline_ms": String("60000"),
      "log_sequence": String("1"),
      "conclusion": String(""),
      ..
    },
  )
  let restored : LeaseState = @json.from_json(json)
  assert_eq(ToJson::to_json(restored), json)
  for
    field in [
      "attempt_id", "lease_until_ms", "server_time_ms", "deadline_ms", "log_sequence",
    ] {
    guard ToJson::to_json(state) is Object(fields) else {
      fail("expected object")
    }
    fields[field] = ToJson::to_json(1)
    try {
      let _ : LeaseState = @json.from_json(ToJson::to_json(fields))
    } catch {
      _ => ()
    } noraise {
      _ => fail("accepted JSON number for \{field}")
    }
  }
}

///|
test "wire string identifiers preserve values beyond JavaScript integer precision" {
  let state : LeaseState = {
    version: 1,
    execution_id: "",
    attempt_id: "9007199254740993",
    state: "leased",
    lease_until_ms: "60000",
    server_time_ms: "0",
    deadline_ms: "0",
    cancel_requested: false,
    log_sequence: "0",
    conclusion: "",
  }
  let json = ToJson::to_json(state)
  assert_true(
    json
    is {
      "attempt_id": String("9007199254740993"),
      "deadline_ms": String("0"),
      ..
    },
  )
  let restored : LeaseState = @json.from_json(json)
  assert_eq(restored.attempt_id, state.attempt_id)
}

///|
test "decimal wire values are canonical nonnegative and bounded" {
  for value in [0L, 1L, 9007199254740993L, 9223372036854775807L] {
    assert_eq(parse_decimal(value.to_string()), Some(value))
  }
  for
    value in [
      "", "-1", "-0", "+1", " 1", "1 ", "1\n", "01", "00", "1.0", "1e3", "0x10",
      "1_000", "../1", "9223372036854775808", "18446744073709551616",
    ] {
    assert_eq(parse_decimal(value), None)
  }
}

///|
test "assignment validates string identifiers and bounded timestamps" {
  let assignment : Assignment = {
    environment: None,
    version: 1,
    attempt_id: "9007199254740993",
    run_id: "2",
    job_id: "3",
    repository: "alice/demo",
    commit_sha: "a".repeat(40),
    lease_until_ms: "60000",
    server_time_ms: "0",
    state: "leased",
    job: {
      variables: {
        "REGION": "east",
        "FALSE": "false",
        "EMPTY": "",
        "LITERAL": "${{ vars.REGION }}",
      },
      dispatch_inputs: { "enabled": true, "count": 2.5 },
      event: Map([]),
      outputs: Map([]),
      needs: Map([]),
      context: Default::default(),
      reports: true,
      dependencies: Denied,
      permissions: {
        contents: SourceOnly,
        actions_read: false,
        checks_write: false,
        pull_requests_write: false,
        packages_write: false,
        id_token_write: false,
      },
      matrix: Map([]),
      strategy: Default::default(),
      id: "build",
      name: "Build",
      runs_on: ["self-hosted"],
      timeout_minutes: 1,
      steps: [],
    },
  }
  assert_true(assignment.has_valid_numbers())
  let restored : Assignment = @json.from_json(ToJson::to_json(assignment))
  assert_eq(restored.attempt_id, "9007199254740993")
  for id in ["0", "-1", "01", "../1", "9223372036854775808"] {
    assert_true(!{ ..assignment, attempt_id: id, }.has_valid_numbers())
    assert_true(!{ ..assignment, run_id: id, }.has_valid_numbers())
    assert_true(!{ ..assignment, job_id: id, }.has_valid_numbers())
  }
  for value in ["", "-1", "1e3", "9223372036854775808"] {
    assert_true(!{ ..assignment, lease_until_ms: value, }.has_valid_numbers())
    assert_true(!{ ..assignment, server_time_ms: value, }.has_valid_numbers())
  }
  assert_true(!{ ..assignment, lease_until_ms: "60001", }.has_valid_numbers())
  assert_true(!{ ..assignment, server_time_ms: "60001", }.has_valid_numbers())
  for
    field in [
      "attempt_id", "run_id", "job_id", "lease_until_ms", "server_time_ms",
    ] {
    guard ToJson::to_json(assignment) is Object(fields) else {
      fail("expected object")
    }
    fields[field] = ToJson::to_json(1)
    try {
      let _ : Assignment = @json.from_json(ToJson::to_json(fields))
    } catch {
      _ => ()
    } noraise {
      _ => fail("accepted JSON number for \{field}")
    }
  }
}

///|
test "log and completion requests use explicit string sequence fields" {
  let log : LogRequest = {
    version: 1,
    sequence: "1",
    step_id: "check",
    stream: "stdout",
    text: "hello",
  }
  let complete : CompleteRequest = {
    version: 1,
    conclusion: "success",
    last_log_sequence: "1",
    outputs: Map([]),
  }
  assert_true(ToJson::to_json(log) is { "sequence": String("1"), .. })
  assert_true(
    ToJson::to_json(complete) is { "last_log_sequence": String("1"), .. },
  )
  let restored_log : LogRequest = @json.from_json(ToJson::to_json(log))
  let restored_complete : CompleteRequest = @json.from_json(
    ToJson::to_json(complete),
  )
  assert_eq(restored_log.sequence, "1")
  assert_eq(restored_complete.last_log_sequence, "1")
}

///|
test "wire job plan has no language-specific optional field representation" {
  let plan : JobPlan = {
    variables: {
      "REGION": "east",
      "FALSE": "false",
      "EMPTY": "",
      "LITERAL": "${{ vars.REGION }}",
    },
    dispatch_inputs: { "enabled": true, "count": 2.5 },
    event: Map([]),
    outputs: Map([]),
    needs: Map([]),
    context: Default::default(),
    reports: true,
    dependencies: Denied,
    permissions: {
      contents: SourceOnly,
      actions_read: false,
      checks_write: false,
      pull_requests_write: false,
      packages_write: false,
      id_token_write: false,
    },
    matrix: Map([]),
    strategy: Default::default(),
    id: "build",
    name: "Build",
    runs_on: ["self-hosted", "linux"],
    timeout_minutes: 10,
    steps: [
      {
        id: "run",
        name: "Run",
        kind: Run({ run: "echo test", shell: "", working_directory: ".", }),
        settings: Default::default(),
        timeout_minutes: 0,
      },
    ],
  }
  let plain = { ..plan, reports: false, }
  assert_true(plain.script_backend() == Native)
  assert_true(plain.supported_by(["scripts", "checkout"]))
  assert_false(plan.supported_by(["scripts", "checkout", "reports"]))
  let expression = {
    ..plain,
    steps: [
      {
        ..plain.steps[0],
        kind: Run({
          run: "echo ${{ github.actor }}",
          shell: "",
          working_directory: ".",
        }),
      },
    ],
  }
  assert_true(expression.script_backend() == Node)
  assert_false(expression.supported_by(["scripts", "checkout"]))
  let oidc = {
    ..plain,
    permissions: { ..plain.permissions, id_token_write: true, },
  }
  assert_false(oidc.supported_by(["scripts", "checkout", "oidc"]))
  let json = ToJson::to_json(plan)
  assert_true(
    json
    is {
      "steps": Array([{ "kind": _, "timeout_minutes": Number(0.0, ..), .. }]),
      ..
    },
  )
  let restored : JobPlan = @json.from_json(json)
  assert_true(restored.context.reference is None)
  let extended = {
    ..restored,
    context: @json.from_json({ "ref": "refs/heads/main", "extension": "x" }),
  }
  assert_eq(extended.context.reference, Some("refs/heads/main"))
  assert_eq(extended.context.extensions.get("extension"), Some("x"))
  assert_eq(ToJson::to_json(restored), json)
}

///|
test "V20 step kinds round trip and reject legacy steps" {
  for
    kind in [
      StepKind::Run({ run: "test", shell: "bash", working_directory: ".", }),
      Checkout,
      SetupMoonBit(MoonBitVersion::parse("nightly").unwrap()),
      Action({
        reference: @actions.parse_reference("actions/checkout@v5"),
        inputs: Map([]),
      }),
    ] {
    let wire = ToJson::to_json(kind)
    let decoded : StepKind = @json.from_json(wire)
    assert_eq(ToJson::to_json(decoded), wire)
  }
  assert_true(
    (Some(
      (
        @json.from_json({
          "id": "old",
          "name": "Old",
          "run": "echo old",
          "shell": "",
          "working_directory": ".",
          "env": {},
          "timeout_minutes": 0,
        }) : StepPlan),
    ) catch {
      _ => None
    })
    is None,
  )
  for value in ["", "stable", "../latest", "0.1;echo bad"] {
    assert_true(
      (Some((@json.from_json(Json::string(value)) : MoonBitVersion)) catch {
        _ => None
      })
      is None,
    )
  }
}

///|
test "dataflow wire messages retain legacy defaults and exact string outputs" {
  let legacy : CompleteRequest = @json.from_json(
    @json.parse(
      "{\"version\":1,\"conclusion\":\"success\",\"last_log_sequence\":\"7\"}",
    ),
  )
  assert_true(legacy.outputs.is_empty())
  let updated = {
    ..legacy,
    outputs: {
      "version": "1.2.3",
      "literal": "${{ needs.other.outputs.value }}",
    },
  }
  let restored : CompleteRequest = @json.from_json(ToJson::to_json(updated))
  assert_eq(restored.outputs.get("literal"), updated.outputs.get("literal"))
}

///|
test "V20 rejects a job missing permissions" {
  let incomplete : Json = {
    "dependencies": "Denied",
    "reports": true,
    "id": "invalid",
    "name": "Invalid",
    "runs_on": ["self-hosted"],
    "timeout_minutes": 1,
    "steps": [],
    "needs": {},
    "outputs": {},
    "matrix": {},
    "strategy": {},
    "context": {},
    "variables": {},
    "dispatch_inputs": {},
    "event": {},
  }
  assert_true(
    (Some((@json.from_json(incomplete) : JobPlan)) catch { _ => None }) is None,
  )
}

///|
test "idle claims keep explicit null and tolerate old and extended envelopes" {
  let idle : ClaimResponse = { version: 1, assignment: None, }
  assert_eq(
    ToJson::to_json(idle).stringify(),
    "{\"version\":1,\"assignment\":null}",
  )
  for
    value in [
      ({ "version": 1 } : Json),
      ({ "version": 1, "assignment": null, "extension": "v2" } : Json),
    ] {
    let decoded : ClaimResponse = @json.from_json(value)
    assert_true(decoded.assignment is None)
  }
  try {
    let _ : ClaimResponse = @json.from_json({
      "version": 1,
      "assignment": false,
    })
  } catch {
    @json.JsonDecodeError(_) => ()
  } noraise {
    _ => fail("invalid assignment accepted")
  }
}

///|
test "worker protocols preserve string revisions and typed rejection details" {
  let isolation : WorkerIsolationRequest = {
    version: 1,
    controller_id: "controller",
    revision: "9007199254740993",
  }
  let encoded = ToJson::to_json(isolation)
  assert_true(
    encoded
    is {
      "version": 1,
      "controller_id": "controller",
      "revision": "9007199254740993",
      ..
    },
  )
  let response : ErrorResponse = @json.from_json({
    "version": 1,
    "error": { "code": "expired", "message": "gone" },
    "extra": true,
  })
  assert_eq(response.error.code, "expired")
  assert_eq(
    ToJson::to_json(response).stringify(),
    "{\"version\":1,\"error\":{\"code\":\"expired\",\"message\":\"gone\"}}",
  )
}

///|
test "execution context retains extensions and validates the embedded container plan" {
  let wire : Json = {
    "ref": "refs/heads/main",
    "container_plan": "{\"job\":null,\"services\":{}}",
    "future": "extra",
  }
  let context : ExecutionContext = @json.from_json(wire)
  assert_eq(context.reference, Some("refs/heads/main"))
  assert_eq(context.extensions.get("future"), Some("extra"))
  assert_true(context.container_plan is Some({ job: None, .. }))
  let encoded = ToJson::to_json(context)
  assert_true(
    encoded
    is {
      "container_plan": String(_),
      "future": "extra",
      "ref": "refs/heads/main",
      ..
    },
  )
  for
    bad in (
      [
        { "container_plan": "{" },
        { "container_plan": Json::string(" ".repeat(65535) + "{}") },
        { "actor": null },
        { "future": 1 },
      ] : Array[Json]) {
    assert_true(
      (Some((@json.from_json(bad) : ExecutionContext)) catch { _ => None })
      is None,
    )
  }
}

///|
test "assignment dataflow and partial strategy wire fields" {
  for
    wire in (
      [
        {},
        { "job-index": 0 },
        { "job-total": 2, "fail-fast": false, "max-parallel": 1 },
      ] : Array[Json]) {
    let strategy : MatrixStrategy = @json.from_json(wire)
    assert_eq(ToJson::to_json(strategy), wire)
  }
  let wire : Json = { "result": "success", "outputs": { "answer": "42" } }
  let need : JobNeed = @json.from_json(wire)
  assert_eq(ToJson::to_json(need), wire)
  assert_true(
    (Some(
      (
        @json.from_json({ "result": "success", "outputs": { "answer": 42 } }) :
        JobNeed),
    ) catch {
      _ => None
    })
    is None,
  )
  assert_true(
    (Some((@json.from_json({ "job-index": "0" }) : MatrixStrategy)) catch {
      _ => None
    })
    is None,
  )
}

///|
test "claim version and capabilities are independently checked" {
  let claim : ClaimRequest = {
    environments: None,
    runner_os: None,
    version,
    assignment_version,
    request_id: "a".repeat(32),
    attempt_token: "b".repeat(64),
    capabilities: capabilities(containers=false),
  }
  assert_true(claim.valid_capabilities())
  for old in 0..<20 {
    assert_false({ ..claim, assignment_version: old, }.valid_capabilities())
  }
  assert_false({ ..claim, assignment_version: 21, }.valid_capabilities())
  for missing in [[], ["scripts", "unspecified"], ["scripts", "scripts"]] {
    assert_false({ ..claim, capabilities: missing, }.valid_capabilities())
  }
}

///|
test "one environment binding owns both precedence and value source" {
  let settings : StepSettings = {
    bindings: {
      "SECRET": Override(Secret("TOKEN")),
      "DYNAMIC": Inherited(Template("${{ github.sha }}")),
      "PLAIN": Inherited(Literal("")),
    },
    condition: Some("always()"),
    continue_on_error: None,
  }
  let decoded : StepSettings = @json.from_json(ToJson::to_json(settings))
  assert_eq(decoded.literals(), { "PLAIN": "" })
  assert_eq(decoded.templates(), {
    "if": "always()",
    "env:DYNAMIC": "${{ github.sha }}",
  })
  assert_eq(decoded.overrides(), ["SECRET"])
  let kind : StepKind = Run({ run: "true", shell: "", working_directory: ".", })
  assert_eq(kind.secret_bindings(decoded), { "SECRET": "TOKEN" })
  for
    invalid in [
      ({ "templates": { "run": "exit 42" }, "secret_env": {}, "env": {} } : Json),
      {
        "bindings": {
          "VALUE": ["Override", ["Literal", "abc"], ["Secret", "TOKEN"]],
        },
      },
    ] {
    assert_true(
      (Some((@json.from_json(invalid) : StepSettings)) catch { _ => None })
      is None,
    )
  }
}
