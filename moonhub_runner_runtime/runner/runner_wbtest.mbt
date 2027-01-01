///|
fn test_step(
  id : String,
  run : String,
  shell~ : String = "bash",
  directory~ : String = ".",
  env~ : Map[String, String] = Map([]),
) -> @protocol.StepPlan {
  {
    id,
    name: id,
    kind: Run({ run, shell, working_directory: directory, }),
    settings: {
      bindings: env.map((_, value) => Inherited(Literal(value))),
      condition: None,
      continue_on_error: None,
    },
    timeout_minutes: 0,
  }
}

///|
fn test_assignment(steps : Array[@protocol.StepPlan]) -> @protocol.Assignment {
  {
    environment: None,
    version: @protocol.assignment_version,
    attempt_id: "1",
    run_id: "1",
    job_id: "1",
    repository: "alice/demo",
    commit_sha: "a".repeat(40),
    lease_until_ms: "60000",
    server_time_ms: "0",
    state: "leased",
    job: {
      variables: Map([]),
      dispatch_inputs: Map([]),
      event: Map([]),
      outputs: Map([]),
      needs: Map([]),
      context: Default::default(),
      reports: false,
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
      timeout_minutes: 1,
      steps,
    },
  }
}

///|
async test "native script execution exposes the workflow run number" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let assignment = test_assignment([
      test_step("check", "test \"$GITHUB_RUN_NUMBER\" = 27"),
    ])
    let assignment = {
      ..assignment,
      job: {
        ..assignment.job,
        context: { ..assignment.job.context, run_number: Some("27"), },
      },
    }
    let result = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
    )
    assert_eq(result.conclusion, "success")
  })
}

///|
priv struct FakeServer {
  logs : Array[@protocol.LogRequest]
  events : Array[@protocol.StepRequest]
  mut execution_id : String
  mut sequence : Int64
  mut started : Int64
  mut heartbeats : Int32
  cancel_after : Int32
  available : Bool
  remaining_ms : Int64
  job_ms : Int64
  dataflow : Bool
}

///|
fn fake_server(
  cancel_after~ : Int32 = 0,
  available~ : Bool = true,
  remaining_ms~ : Int64 = 60000L,
  job_ms~ : Int64 = 60000L,
  dataflow~ : Bool = true,
) -> FakeServer {
  {
    logs: [],
    events: [],
    execution_id: "",
    sequence: 0L,
    started: 0L,
    heartbeats: 0,
    cancel_after,
    available,
    remaining_ms,
    job_ms,
    dataflow,
  }
}

///|
async fn FakeServer::post(
  self : FakeServer,
  operation : String,
  body : Json,
  until : Int64,
) -> (@protocol.LeaseState, Int64) {
  let now = monotonic_ms()
  let mut conclusion = ""
  if operation == "start" {
    let request : @protocol.ExecutionRequest = @json.from_json(body)
    self.execution_id = request.execution_id
    self.started = now
  } else if operation == "heartbeat" {
    self.heartbeats += 1
    if !self.available {
      @async.sleep(Int64::max(1L, until - now + 100L).to_int())
      raise TransportFailure
    }
  } else if operation == "logs" {
    let request : @protocol.LogRequest = @json.from_json(body)
    self.logs.push(request)
    assert_eq(request.sequence, (self.sequence + 1L).to_string())
    self.sequence += 1L
  } else if operation == "steps" {
    self.events.push(@json.from_json(body))
  } else if operation == "complete" {
    guard body is Object(fields) else { fail("invalid completion") }
    assert_eq(fields.contains("outputs"), self.dataflow)
    let request : @protocol.CompleteRequest = @json.from_json(body)
    assert_eq(request.last_log_sequence, self.sequence.to_string())
    conclusion = request.conclusion
  }
  (
    {
      version: 1,
      execution_id: self.execution_id,
      attempt_id: "1",
      state: if operation == "complete" {
        "completed"
      } else {
        "running"
      },
      lease_until_ms: (self.started + self.remaining_ms).to_string(),
      server_time_ms: now.to_string(),
      deadline_ms: (self.started + self.job_ms).to_string(),
      cancel_requested: self.cancel_after > 0 &&
      self.heartbeats >= self.cancel_after,
      log_sequence: self.sequence.to_string(),
      conclusion,
    },
    now,
  )
}

///|
fn test_options(launcher : String, workspace : String) -> Options {
  {
    server: "http://127.0.0.1:1",
    workspace,
    launcher,
    allow_http: true,
    mode: UnsafeLocal,
    heartbeat_ms: 50,
  }
}

///|
async test "malformed assignment strings are rejected before execution" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let assignment = test_assignment([test_step("check", "touch executed")])
    for
      invalid in [
        { ..assignment, attempt_id: "../1", },
        { ..assignment, attempt_id: "9223372036854775808", },
        { ..assignment, run_id: "0", },
        { ..assignment, job_id: "01", },
        { ..assignment, server_time_ms: "-1", },
        {
          ..assignment,
          version: 19,
          job: {
            ..assignment.job,
            runs_on: ["self-hosted", "windows", "x64", "windows-2025"],
          },
        },
        {
          ..assignment,
          version: 19,
          job: {
            ..assignment.job,
            permissions: { ..assignment.job.permissions, id_token_write: true, },
          },
        },
        { ..assignment, lease_until_ms: "60001", },
        {
          ..assignment,
          version: 19,
          job: { ..assignment.job, outputs: { "value": "literal" }, },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: {
            ..assignment.job,
            needs: {
              "prepare": {
                result: "success",
                outputs: { "value": "x".repeat(270337) },
              },
            },
          },
        },
        {
          ..assignment,
          version: 19,
          job: { ..assignment.job, dispatch_inputs: { "enabled": true }, },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: {
            ..assignment.job,
            dispatch_inputs: { "nested": { "invalid": true } },
          },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: {
            ..assignment.job,
            dispatch_inputs: { "large": Json::string("x".repeat(65535)) },
          },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: {
            ..assignment.job,
            event: { "large": Json::string("x".repeat(196608)) },
          },
        },
        {
          ..assignment,
          version: 19,
          job: { ..assignment.job, variables: { "REGION": "east" }, },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: { ..assignment.job, variables: { "lower": "east" }, },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: { ..assignment.job, variables: { "GITHUB_TOKEN": "east" }, },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: { ..assignment.job, variables: { "VALUE": "nul\u{0000}" }, },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: { ..assignment.job, variables: { "VALUE": "x".repeat(49153) }, },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: {
            ..assignment.job,
            variables: Map::from_iter(
              Array::makei(501, n => ("V" + n.to_string(), "")).iter(),
            ),
          },
        },
        {
          ..assignment,
          version: @protocol.assignment_version,
          job: {
            ..assignment.job,
            variables: Map::from_iter(
              Array::makei(6, n => ("V" + n.to_string(), "x".repeat(49152))).iter(),
            ),
          },
        },
      ] {
      let server = fake_server(dataflow=true)
      try
        ignore(
          execute_assignment(
            validate_assignment(invalid, test_options(launcher, workspace)),
            (operation, body, until) => server.post(operation, body, until),
          ),
        )
      catch {
        InvalidConfiguration(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid assignment numbers")
      }
      assert_eq(server.execution_id, "")
    }
    assert_true(!@fs.exists(workspace + "/executed"))
  })
}

///|
async test "malformed lease strings stop runner before executing steps" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server(dataflow=true)
    let assignment = test_assignment([test_step("check", "touch executed")])
    for
      field in [
        "lease_until_ms", "server_time_ms", "deadline_ms", "log_sequence",
      ] {
      for value in ["-1", "01", "1e3", "9223372036854775808"] {
        let report = execute_assignment(
          validate_assignment(assignment, test_options(launcher, workspace)),
          (operation, body, until) => {
            let (state, sent) = server.post(operation, body, until)
            let state = match field {
              "lease_until_ms" => { ..state, lease_until_ms: value, }
              "server_time_ms" => { ..state, server_time_ms: value, }
              "deadline_ms" => { ..state, deadline_ms: value, }
              _ => { ..state, log_sequence: value, }
            }
            (state, sent)
          },
        )
        assert_eq(report.conclusion, "lost")
        assert_true(!report.reported)
        assert_true(!@fs.exists(workspace + "/executed"))
      }
    }
  })
}

///|
test "UTF-8 streaming retains split code points and bounds incomplete input" {
  let bytes = @utf8.encode("hello\u{4e2d}\u{1f680}")
  for cut = 1; cut < bytes.length(); cut = cut + 1 {
    let (first, tail) = decode_chunk(bytes[:cut].to_owned())
    let (second, pending) = decode_chunk(
      Bytes::from_array([..tail.to_array(), ..bytes[cut:].to_array()]),
    )
    assert_eq(
      first + second + @utf8.decode_lossy(pending),
      "hello\u{4e2d}\u{1f680}",
    )
  }
  assert_eq(decode_chunk(b"\xff").0, "\u{fffd}")
}

///|
async test "steps share workspace but not shell environment and upload both streams" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let assignment = test_assignment([
      test_step(
        "one",
        "export LEAK=bad\nprintf '%s' \"$VALUE\" > value\nprintf 'first\\n'\nprintf 'error\\n' >&2",
        env={ "VALUE": "saved" },
      ),
      test_step(
        "two", "test -z \"${LEAK:-}\"\ntest \"$(cat value)\" = saved\ntest \"$HOME\" = \"$GITHUB_WORKSPACE/.home\"\nprintf 'second\\n'",
      ),
    ])
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
    assert_eq(report.steps.map(step => step.progress.state()), [
      "success", "success",
    ])
    assert_eq(
      server.events.map(event => {
        @protocol.StepProgress::Reported(event.report).state()
      }),
      ["running", "success", "running", "success"],
    )
    assert_true(
      server.logs.any(log => {
        log.stream == "stderr" && log.text.contains("error")
      }),
    )
    assert_true(
      server.logs.any(log => log.step_id == "two" && log.text.contains("second")),
    )
    let installed_config = "/opt/moon/config.json"
    let job_config = workspace + "/.home/.moon/config.json"
    if @fs.exists(installed_config) {
      assert_eq(
        @fs.read_file(job_config).text(),
        @fs.read_file(installed_config).text(),
      )
    } else {
      assert_false(@fs.exists(job_config))
    }
  })
}

///|
async test "implicit bash and explicit bash retain their different pipefail behavior" {
  for (shell, expected) in [("", "success"), ("bash", "failure")] {
    @test_support.with_runner_workspace((_, launcher, workspace) => {
      let server = fake_server()
      let report = execute_assignment(
        validate_assignment(
          test_assignment([test_step("pipe", "false | true", shell~)]),
          test_options(launcher, workspace),
        ),
        (operation, body, until) => server.post(operation, body, until),
      )
      assert_eq(report.conclusion, expected)
    })
  }
}

///|
async test "a failed step skips later steps" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let report = execute_assignment(
      validate_assignment(
        test_assignment([
          test_step("bad", "exit 7"),
          test_step("skip", "touch should-not-exist"),
        ]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => server.post(operation, body, until),
    )
    assert_eq(report.conclusion, "failure")
    assert_eq(report.steps[0].progress.exit_code(), 7)
    assert_eq(report.steps[1].progress.state(), "skipped")
    assert_true(!@fs.exists(workspace + "/should-not-exist"))
  })
}

///|
async test "background pipe holders do not block later steps and are cleaned up at job end" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let report = execute_assignment(
      validate_assignment(
        test_assignment([
          test_step("background", "(sleep 2; touch late) &"),
          test_step("next", "test ! -e late"),
        ]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => server.post(operation, body, until),
    )
    assert_eq(report.conclusion, "success")
    @async.sleep(2100)
    assert_true(!@fs.exists(workspace + "/late"))
  })
}

///|
async test "cancellation kills shell and background process group" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server(cancel_after=2)
    let report = execute_assignment(
      validate_assignment(
        test_assignment([test_step("long", "(sleep 1; touch survivor) &\nwait")]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => server.post(operation, body, until),
    )
    assert_eq(report.conclusion, "cancelled")
    @async.sleep(1100)
    assert_true(!@fs.exists(workspace + "/survivor"))
  })
}

///|
async test "task cancellation reports cancelled and kills the process group" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let completed : Ref[String?] = { val: None, }
    let terminated = Ref(false)
    @async.with_task_group(group => {
      let task = group.spawn(() => {
        defer {
          terminated.val = true
        }
        ignore(
          execute_assignment(
            validate_assignment(
              test_assignment([
                test_step("long", "(sleep 1; touch survivor) & wait"),
              ]),
              test_options(launcher, workspace),
            ),
            (operation, body, until) => {
              if operation == "complete" {
                let request : @protocol.CompleteRequest = @json.from_json(body)
                completed.val = Some(request.conclusion)
              }
              server.post(operation, body, until)
            },
          ),
        )
      })
      while !server.events.any(event => event.report is Running) {
        @async.sleep(10)
      }
      task.cancel()
    })
    assert_true(terminated.val)
    assert_eq(completed.val, Some("cancelled"))
    @async.sleep(1100)
    assert_true(!@fs.exists(workspace + "/survivor"))
  })
}

///|
async test "lost lease stops execution without waiting indefinitely for heartbeat" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server(available=false, remaining_ms=1400L)
    let began = monotonic_ms()
    let report = execute_assignment(
      validate_assignment(
        test_assignment([test_step("long", "sleep 1; touch survivor")]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => server.post(operation, body, until),
    )
    assert_eq(report.conclusion, "lost")
    assert_true(!report.reported)
    assert_true(
      report.diagnostics
      .unwrap()
      .any(event => event.phase == "heartbeat" && event.remaining_ms is Some(_)),
    )
    assert_true(monotonic_ms() - began < 3000L)
    @async.sleep(1100)
    assert_true(!@fs.exists(workspace + "/survivor"))
  })
}

///|
async test "working directory symlinks cannot select a path outside workspace" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let server = fake_server()
    let report = execute_assignment(
      validate_assignment(
        test_assignment([
          test_step("link", "ln -s '" + root + "' outside"),
          test_step("escape", "touch sentinel", directory="outside"),
        ]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => server.post(operation, body, until),
    )
    assert_eq(report.conclusion, "failure")
    assert_true(!@fs.exists(root + "/sentinel"))
  })
}

///|
async test "output limits stop noisy steps without unbounded buffering" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let events = []
    let report = execute_assignment(
      validate_assignment(
        test_assignment([
          test_step(
            "noisy", "while :; do printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n'; done",
          ),
        ]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => server.post(operation, body, until),
      send_event=req => events.push(req.event),
    )
    assert_true(events.any(event => event.kind is LogLimit))
    assert_eq(report.conclusion, "failure")
    assert_true(server.logs.length() <= 4096)
    assert_true(
      server.logs
      .map(log => @utf8.encode(log.text).length())
      .fold(init=0, (sum, n) => sum + n) <=
      1048576,
    )
  })
}

///|
async test "job deadline stops a step and skips later commands" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server(job_ms=1400L)
    let events = []
    let report = execute_assignment(
      validate_assignment(
        test_assignment([
          test_step("timeout", "sleep 1; touch survivor"),
          test_step("skip", "touch skipped"),
        ]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => server.post(operation, body, until),
      send_event=req => events.push(req.event),
    )
    assert_true(
      events.any(event => {
        event.kind is JobTimeout && event.limit_ms == Some(60000)
      }),
    )
    assert_eq(report.conclusion, "timed_out")
    assert_eq(report.steps[1].progress.state(), "skipped")
    @async.sleep(1100)
    assert_true(!@fs.exists(workspace + "/survivor"))
    assert_true(!@fs.exists(workspace + "/skipped"))
  })
}

///|
async test "reserved loader environment and reused workspaces fail before start" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    for
      name in [
        "BASH_ENV", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES", "MOONHUB_TOKEN",
      ] {
      let server = fake_server()
      let plan = test_assignment([
        test_step("bad", "echo bad", env=Map([(name, "bad")])),
      ])
      try
        ignore(
          execute_assignment(
            validate_assignment(plan, test_options(launcher, workspace)),
            (operation, body, until) => server.post(operation, body, until),
          ),
        )
      catch {
        InvalidConfiguration(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted loader environment")
      }
      assert_eq(server.execution_id, "")
    }
    @fs.write_file(workspace + "/existing", "keep")
    let server = fake_server()
    try
      ignore(
        execute_assignment(
          validate_assignment(
            test_assignment([test_step("bad", "echo bad")]),
            test_options(launcher, workspace),
          ),
          (operation, body, until) => server.post(operation, body, until),
        ),
      )
    catch {
      InvalidConfiguration(_) => ()
      err => raise err
    } noraise {
      _ => fail("reused existing workspace")
    }
    assert_eq(@fs.read_file(workspace + "/existing").text(), "keep")
  })
}

///|
async test "checkout materializes pinned source at its own step and logs a successful outcome" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let source_dir = root + "/source"
    @fs.mkdir(source_dir)
    @fs.write_file(source_dir + "/README.md", "pinned\n")
    let archive = root + "/source.tar"
    assert_eq(
      @process.run("tar", ["-cf", archive, "-C", source_dir, "README.md"]),
      0,
    )
    let bytes = @fs.read_file(archive).binary()
    let server = fake_server()
    let mut fetched = 0
    let checkout : @protocol.StepPlan = {
      ..test_step("checkout", "", shell=""),
      kind: Checkout,
    }
    let assignment = {
      ..test_assignment([
        test_step("before", "test ! -f README.md"),
        checkout,
        test_step(
          "after", "test -f README.md; grep -q pinned README.md; test ! -d .git",
        ),
      ]),
      version: @protocol.assignment_version,
    }
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      source=() => {
        fetched += 1
        bytes
      },
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
    assert_eq(fetched, 1)
    assert_true(report.steps.all(step => step.progress.state() == "success"))
    assert_true(
      server.logs.any(log => {
        log.step_id == "checkout" &&
        log.text.contains("Checked out pinned source")
      }),
    )
  })
}

///|
async test "checkout failure is attributed to the action and prevents subsequent scripts" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let checkout : @protocol.StepPlan = {
      ..test_step("checkout", "", shell=""),
      kind: Checkout,
    }
    let assignment = {
      ..test_assignment([checkout, test_step("after", "touch executed")]),
      version: @protocol.assignment_version,
    }
    let events = []
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => {
        if operation == "steps" && server.events.length() == 2 {
          raise Rejected(409)
        }
        server.post(operation, body, until)
      },
      send_event=req => events.push(req.event),
    )
    assert_true(report.reported)
    assert_true(server.events[1].report is Finished(Failure(_)))
    assert_true(
      events.any(event => {
        event.phase == "steps" &&
        event.status == Some(409) &&
        event.step_id == "checkout"
      }),
    )
    assert_eq(report.conclusion, "failure")
    assert_eq(report.steps[0].progress.state(), "failure")
    assert_eq(report.steps[1].progress.state(), "skipped")
    assert_true(!@fs.exists(workspace + "/executed"))
    assert_true(
      server.logs.any(log => {
        log.step_id == "checkout" && log.text.contains("source checkout failed")
      }),
    )
  })
}

///|
async test "implicit checkout service errors preserve coordinator diagnostics" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    for code in [300, 400, 401, 403, 404, 408, 409, 413, 422, 425, 429, 500] {
      let server = fake_server(dataflow=true)
      let workspace = workspace + "/source-error-" + code.to_string()
      @fs.mkdir(workspace)
      let assignment = {
        ..action_assignment([test_step("run", "touch executed")]),
        version: @protocol.assignment_version,
      }
      let report = execute_assignment(
        validate_assignment(assignment, test_options(launcher, workspace)),
        (operation, body, until) => server.post(operation, body, until),
        implicit_source=_ => raise Rejected(code),
        action_node=default_action_node(),
        action_runtime=default_action_runtime(),
      )
      let retryable = code < 400 ||
        code >= 500 ||
        [401, 408, 409, 425, 429].contains(code)
      assert_eq(report.conclusion, if retryable { "lost" } else { "failure" })
      assert_eq(report.reported, !retryable, msg=code.to_string())
      assert_true(server.events.is_empty())
      assert_true(
        report.steps.all(step => step.progress is Reported(Finished(Skipped))),
      )
      assert_true(!@fs.exists(workspace + "/repository/executed"))
    }
    let server = fake_server(dataflow=true)
    let workspace = workspace + "/source-error-diagnostic"
    @fs.mkdir(workspace)
    let assignment = {
      ..action_assignment([test_step("run", "touch executed")]),
      version: @protocol.assignment_version,
    }
    let events = []
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      send_event=req => events.push(req.event),
      implicit_source=_ => {
        raise ServiceFailure(400, "fatal: pinned commit is unavailable")
      },
      action_node=default_action_node(),
      action_runtime=default_action_runtime(),
    )
    assert_eq(report.conclusion, "failure")
    assert_true(report.reported)
    assert_true(server.events.is_empty())
    assert_eq(events.length(), 1)
    assert_eq(events[0].status, Some(400))
    assert_true(!@fs.exists(workspace + "/repository/executed"))
    assert_true(
      server.logs.any(log => {
        log.stream == "stderr" &&
        log.text.contains("source archive service failed (HTTP 400)") &&
        log.text.contains("fatal: pinned commit is unavailable")
      }),
      msg=server.logs.map(log => log.text).join(""),
    )
  })
}

///|
async test "runner rejects unknown mixed repeated or legacy-version actions before start" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let base : @protocol.StepPlan = {
      ..test_step("checkout", "", shell=""),
      kind: Checkout,
    }
    for
      step in [
        {
          ..base,
          settings: {
            ..base.settings,
            bindings: { "X": Override(Literal("ignored")) },
          },
        },
      ] {
      let server = fake_server()
      let assignment = {
        ..test_assignment([step]),
        version: @protocol.assignment_version,
      }
      try
        ignore(
          execute_assignment(
            validate_assignment(assignment, test_options(launcher, workspace)),
            (operation, body, until) => server.post(operation, body, until),
          ),
        )
      catch {
        InvalidConfiguration(_) => ()
        err => raise err
      } noraise {
        _ => fail("unsafe action accepted")
      }
      assert_eq(server.execution_id, "")
    }
    for
      assignment in [
        { ..test_assignment([base]), version: 1, },
        {
          ..test_assignment([base, { ..base, id: "second", }]),
          version: @protocol.assignment_version,
        },
      ] {
      let server = fake_server()
      try
        ignore(
          execute_assignment(
            validate_assignment(assignment, test_options(launcher, workspace)),
            (operation, body, until) => server.post(operation, body, until),
          ),
        )
      catch {
        InvalidConfiguration(_) => ()
        err => raise err
      } noraise {
        _ => fail("incompatible or repeated action accepted")
      }
      assert_eq(server.execution_id, "")
    }
  })
}

///|
async test "validation owns its steps and nested mutable maps" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let assignment = test_assignment([
      test_step("check", "test \"$CHECK\" = yes", env={ "CHECK": "yes" }),
    ])
    let validated = validate_assignment(
      assignment,
      test_options(launcher, workspace),
    )
    assignment.job.steps[0].settings.bindings["CHECK"] = Override(Literal("no"))
    assignment.job.steps[0] = test_step("swap", "exit 42")
    let report = execute_assignment(validated, (operation, body, until) => {
      server.post(operation, body, until)
    })
    assert_eq(report.conclusion, "success")
  })
}

///|
async test "execution rechecks the lease and workspace before start" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let assignment = test_assignment([test_step("check", "true")])
    let validated = validate_assignment(
      assignment,
      test_options(launcher, workspace),
    )
    for expired in [true, false] {
      if !expired {
        @fs.mkdir(workspace + "/unexpected")
      }
      let plan = if expired {
        { ..validated, lease_deadline: 0L, }
      } else {
        validated
      }
      try {
        ignore(
          execute_assignment(plan, (operation, body, until) => {
            server.post(operation, body, until)
          }),
        )
        fail("accepted a stale validated assignment")
      } catch {
        InvalidConfiguration(_) => ()
        err => raise err
      }
      assert_eq(server.execution_id, "")
    }
  })
}

///|
async test "a stalled diagnostic endpoint cannot displace failure or block completion" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let captured = []
    let report = execute_assignment(
      validate_assignment(
        test_assignment([test_step("bad", "exit 7")]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => {
        if operation == "complete" {
          @async.sleep(2700)
          if monotonic_ms() >= until {
            raise TransportFailure
          }
        }
        server.post(operation, body, until)
      },
      send_event=request => {
        captured.push(request.event)
        @async.sleep(5000)
        captured.push(request.event)
      },
    )
    assert_true(report.reported)
    assert_eq(report.conclusion, "failure")
    assert_eq(captured.length(), 1)
    assert_true(captured[0].kind is ProcessExit)
    assert_eq(captured[0].exit_code, Some(7))
    assert_eq(captured[0].step_id, "bad")
  })
}

///|
async test "a short lease cancels stalled diagnostics before completion" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server(remaining_ms=2200L)
    let order = []
    let mut retry_at = 0L
    let mut completed_at = 0L
    let report = execute_assignment(
      validate_assignment(
        test_assignment([test_step("bad", "exit 7")]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => {
        if operation == "steps" && server.events.length() == 2 {
          retry_at = monotonic_ms()
          order.push("retry")
          @async.pause()
        }
        if operation == "complete" {
          completed_at = monotonic_ms()
          order.push("complete")
        }
        server.post(operation, body, until)
      },
      send_event=_ => {
        order.push("send")
        defer order.push("stopped")
        @async.sleep(5000)
      },
    )
    assert_true(report.reported)
    assert_true(completed_at - retry_at < 500L)
    assert_eq(order.last(), Some("complete"))
    assert_true(order.contains("send"))
    assert_true(
      order.search("retry").unwrap() < order.search("stopped").unwrap(),
    )
  })
}

///|
async test "rejected completion keeps the process failure and last confirmed log sequence" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server()
    let report = execute_assignment(
      validate_assignment(
        test_assignment([test_step("bad", "echo hello; exit 7")]),
        test_options(launcher, workspace),
      ),
      (operation, body, until) => {
        if operation == "complete" {
          raise Rejected(409)
        }
        server.post(operation, body, until)
      },
      send_event=_ => raise TransportFailure,
    )
    assert_false(report.reported)
    let events = report.diagnostics.unwrap()
    assert_eq(events[0].exit_code, Some(7))
    assert_eq(events[1].phase, "complete")
    assert_eq(events[1].status, Some(409))
    assert_eq(events[1].sequence, Some(1))
  })
}

///|
async test "step and checkout timeouts retain the configured scope and duration" {
  for checkout in [true, false] {
    @test_support.with_runner_workspace((_, launcher, workspace) => {
      let server = fake_server()
      let events = []
      let step = {
        ..test_step("probe", "exit 0"),
        timeout_minutes: 1,
        settings: {
          bindings: { "VALUE": Override(Secret("TOKEN")) },
          condition: None,
          continue_on_error: None,
        },
      }
      let report = execute_assignment(
        validate_assignment(
          test_assignment([step]),
          test_options(launcher, workspace),
        ),
        (operation, body, until) => server.post(operation, body, until),
        source?=if checkout {
          Some(() => {
            @async.with_timeout(1, () => {
              @async.sleep(5000)
              b""
            })
          })
        } else {
          None
        },
        secrets=_ => raise Stopped("timed_out"),
        send_event=request => events.push(request.event),
      )
      assert_true(report.reported)
      if checkout {
        assert_true(
          events[0]
          is {
            kind: CheckoutTimeout,
            limit_ms: Some(30000),
            elapsed_ms: Some(_),
            ..
          },
        )
      } else {
        assert_true(
          events[0]
          is {
            kind: StepTimeout,
            limit_ms: Some(60000),
            elapsed_ms: Some(_),
            ..
          },
        )
      }
    })
  }
}
