///|
async test "native action execution preserves environment secrets output state and posts across processes" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let source_dir = root + "/source"
    let action = source_dir + "/.github/actions/fixture"
    @fs.mkdir(action, recursive=true)
    @fs.write_text(
      action + "/action.yml",
      (
        #|inputs:
        #|  access-token:
        #|    default: ''
        #|runs:
        #|  using: node24
        #|  main: main.cjs
        #|  post: post.cjs
      ),
    )
    @fs.write_text(
      action + "/main.cjs",
      (
        #|const fs = require('fs');
        #|if (process.env.ACTIONS_RUNTIME_TOKEN !== 'artifact-runtime-private' || process.env.ACTIONS_RESULTS_URL !== 'https://moonhub.example') process.exit(4);
        #|if (process.env.MOONHUB_ACTION_ARTIFACT_TOKEN) process.exit(5);
        #|console.log(process.env.ACTIONS_RUNTIME_TOKEN);
        #|if (process.env['INPUT_ACCESS-TOKEN'] !== 'issued-value') process.exit(2);
        #|if (process.env['INPUT_REF-LABEL'] !== '${{ secrets.NOT_RECURSIVE }}') process.exit(3);
        #|fs.appendFileSync(process.env.GITHUB_ENV, 'EXPORTED=action-value\n');
        #|fs.appendFileSync(process.env.GITHUB_OUTPUT, 'result=ready\n');
        #|fs.appendFileSync(process.env.GITHUB_STATE, 'saved=cleanup-value\n');
        #|fs.writeFileSync(process.env.GITHUB_WORKSPACE + '/executed', 'yes');
      ),
    )
    @fs.write_text(
      action + "/post.cjs",
      (
        #|require('fs').writeFileSync(process.env.GITHUB_WORKSPACE + '/post', process.env.STATE_saved);
      ),
    )
    let archive = root + "/source.tar"
    assert_eq(
      @process.run("tar", ["-cf", archive, "-C", source_dir, ".github"]).exit_code,
      0,
    )
    let bytes = @fs.read_binary(archive)
    let fixture = {
      ..test_step("action", "", shell=""),
      kind: Action({
        reference: @actions.parse_reference("./.github/actions/fixture"),
        inputs: {
          "access-token": Secret("ACCESS_TOKEN"),
          "ref-label": Literal("${{ secrets.NOT_RECURSIVE }}"),
        },
      }),
      settings: {
        bindings: { "EXPORTED": Inherited(Literal("workflow")) },
        condition: None,
        continue_on_error: None,
      },
    }
    let assignment = {
      ..action_assignment([
        fixture,
        {
          ..test_step(
            "after", "test \"$EXPORTED\" = action-value; test -f executed; test ! -f post; test \"$RESULT\" = ready; test -z \"${INPUT_ACCESS_TOKEN:-}\"",
          ),
          settings: {
            bindings: {
              "RESULT": Inherited(
                Template("${{ steps.action.outputs.result }}"),
              ),
              "EXPORTED": Inherited(Literal("workflow")),
            },
            condition: None,
            continue_on_error: None,
          },
        },
      ]),
      version: @protocol.assignment_version,
    }
    let server = fake_server()
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let runtime = @fs.realpath("runner/actions/runtime.mjs")
    let report = execute_assignment(
      validate_assignment(assignment, {
        ..test_options(launcher, workspace),
        server: "https://moonhub.example",
      }),
      (operation, body, until) => server.post(operation, body, until),
      source=() => bytes,
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=runtime,
      artifacts=request => {
        assert_eq(request.origin, "https://moonhub.example")
        assert_eq(request.execution_id, server.execution_id)
        {
          token: "artifact-runtime-private",
          results_url: request.origin,
          expires_ms: "9999999999999",
        }
      },
      secrets=request => {
        assert_eq(request.step_id, "action")
        { version: 1, env: { "INPUT_ACCESS-TOKEN": "issued-value" }, }
      },
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
    assert_false(
      server.logs
      .map(log => log.text)
      .join("")
      .contains("artifact-runtime-private"),
    )
    assert_eq(report.steps.map(step => step.progress.state()), [
      "success", "success",
    ])
    assert_eq(@fs.read_text(workspace + "/repository/post"), "cleanup-value")
    assert_true(@fs.exists(workspace + "/.home/.moon"))
    assert_true(
      !@fs.read_text(workspace + "/.tmp/state.json").contains("issued-value"),
    )
  })
}

///|
async test "native runtime continues status cleanup after failure and reports skipped steps" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let assignment = {
      ..action_assignment([
        test_step("fail", "exit 7"),
        test_step("skipped", "touch must-not-run"),
        {
          ..test_step("failure", "touch failure-cleanup"),
          settings: {
            bindings: Map([]),
            condition: Some("failure()"),
            continue_on_error: None,
          },
        },
        {
          ..test_step("always", "touch always-cleanup"),
          settings: {
            bindings: Map([]),
            condition: Some("always()"),
            continue_on_error: None,
          },
        },
      ]),
      version: @protocol.assignment_version,
    }
    let server = fake_server()
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "failure")
    assert_true(report.reported)
    assert_eq(report.steps.map(step => step.progress.state()), [
      "failure", "skipped", "success", "success",
    ])
    assert_true(!@fs.exists(workspace + "/repository/must-not-run"))
    assert_true(@fs.exists(workspace + "/repository/failure-cleanup"))
    assert_true(@fs.exists(workspace + "/repository/always-cleanup"))
  })
}

///|
async test "native cancellation stops action runtime child process groups" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let assignment = {
      ..action_assignment([
        {
          ..test_step("sleep", "sleep 20; touch survivor"),
          settings: {
            bindings: Map([]),
            condition: Some("always()"),
            continue_on_error: None,
          },
        },
      ]),
      version: @protocol.assignment_version,
    }
    let server = fake_server(cancel_after=2)
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "cancelled")
    assert_true(report.reported)
    assert_true(!@fs.exists(workspace + "/repository/survivor"))
  })
}

///|
async test "native action jobs keep MoonBit setup outside the checkout directory" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let source_dir = root + "/source"
    @fs.mkdir(source_dir)
    @fs.write_text(source_dir + "/README.md", "pinned")
    let archive = root + "/source.tar"
    assert_eq(
      @process.run("tar", ["-cf", archive, "-C", source_dir, "README.md"]).exit_code,
      0,
    )
    let bytes = @fs.read_binary(archive)
    let assignment = {
      ..action_assignment([
        setup_step("setup", "nightly"),
        { ..test_step("checkout", "", shell=""), kind: Checkout, },
        {
          ..test_step(
            "after",
            (
              #|test -f README.md
              #|test "$MOON_HOME" = "$HOME/moonbit-0"
              #|test "$(moon version --all)" = nightly
            ),
          ),
          settings: {
            bindings: Map([]),
            condition: Some("success()"),
            continue_on_error: None,
          },
        },
      ]),
      version: @protocol.assignment_version,
    }
    let server = fake_server()
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      source=() => bytes,
      moonbit_installer=() => @utf8.encode(fixture_installer),
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
    assert_true(report.steps.all(step => step.progress.state() == "success"))
    assert_true(@fs.exists(workspace + "/.home/moonbit-0/bin/moon"))
  })
}

///|
async test "a source grant rejection does not fail skipped checkout or an unrelated action" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let assignment = {
      ..action_assignment([
        {
          ..test_step("checkout", "", shell=""),
          kind: Action({
            reference: @actions.parse_reference("actions/checkout@v5"),
            inputs: Map([]),
          }),
          settings: {
            bindings: Map([]),
            condition: Some("false"),
            continue_on_error: None,
          },
        },
        test_step(
          "prepare",
          (
            #|mkdir fixture
            #|printf '%s\n' 'runs: {using: node24, main: main.cjs}' > fixture/action.yml
            #|printf '%s\n' 'console.log("local action ran")' > fixture/main.cjs
          ),
        ),
        {
          ..test_step("local", "", shell=""),
          kind: Action({
            reference: @actions.parse_reference("./fixture"),
            inputs: Map([]),
          }),
        },
      ]),
      version: @protocol.assignment_version,
    }
    let server = fake_server()
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      source=() => fail("unexpected archive"),
      source_runtime=request => {
        assert_eq(request.execution_id, server.execution_id)
        raise Rejected(403)
      },
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
    assert_eq(report.steps.map(step => step.progress.state()), [
      "skipped", "success", "success",
    ])
    assert_true(
      server.logs.any(log => {
        log.step_id == "local" && log.text.contains("local action ran")
      }),
    )
  })
}

///|
async test "contents none jobs do not fetch source or expose a source token" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let base = action_assignment([
      test_step("check", "test -z \"$TOKEN\"; echo no-source"),
    ])
    let assignment = {
      ..base,
      version: @protocol.assignment_version,
      job: {
        ..base.job,
        permissions: {
          contents: Denied,
          actions_read: false,
          checks_write: false,
          pull_requests_write: false,
          id_token_write: false,
        },
        steps: [
          {
            ..base.job.steps[0],
            settings: {
              bindings: { "TOKEN": Override(Template("${{ github.token }}")) },
              condition: None,
              continue_on_error: None,
            },
          },
        ],
      },
    }
    let server = fake_server()
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      source=() => fail("unexpected source"),
      source_runtime=_ => fail("unexpected source credential"),
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
  })
}

///|
test "runner environment checks prevent mislabeled distro versions and architectures" {
  validate_runner_environment(
    ["self-hosted", "linux", "x64", "debian-12"],
    "ID=debian\nVERSION_ID=12",
    "x86_64",
  )
  try
    validate_runner_environment(
      ["self-hosted", "linux", "debian-12"],
      "ID=ubuntu\nVERSION_ID=24.04",
      "x86_64",
    )
  catch {
    InvalidConfiguration(_) => ()
    error => raise error
  } noraise {
    _ => fail("accepted Ubuntu for a Debian environment")
  }
  for
    (label, version) in [
      ("ubuntu-24.04-slim", "24.04"),
      ("ubuntu-22.04", "22.04"),
    ] {
    try
      validate_runner_environment(
        ["self-hosted", "linux", "x64", label],
        "ID=ubuntu\nVERSION_ID=" + version,
        "x86_64",
      )
    catch {
      InvalidConfiguration(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted a retired VM runner label")
    }
  }
  let labels = ["self-hosted", "linux", "x64", "ubuntu-24.04"]
  for
    (release, arch) in [
      ("ID=debian\nVERSION_ID=12", "x86_64"),
      ("ID=ubuntu\nVERSION_ID=22.04", "x86_64"),
      ("ID=ubuntu\nVERSION_ID=24.04", "aarch64"),
    ] {
    try validate_runner_environment(labels, release, arch) catch {
      InvalidConfiguration(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted incompatible runner environment")
    }
  }
}

///|
async test "version six passes typed matrix and strategy through the native runtime" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let base = action_assignment([
      {
        ..test_step(
          "matrix", "test \"$TARGET\" = native; test \"$INDEX\" = 0; test \"$JOB\" = build",
        ),
        settings: {
          bindings: {
            "TARGET": Override(Template("${{ matrix.target }}")),
            "INDEX": Override(Template("${{ strategy.job-index }}")),
            "JOB": Override(Template("${{ github.job }}")),
          },
          condition: None,
          continue_on_error: None,
        },
      },
    ])
    let assignment = {
      ..base,
      version: @protocol.assignment_version,
      job: {
        ..base.job,
        id: "build",
        matrix: { "target": Json::string("native") },
        strategy: @json.from_json({ "job-index": 0 }),
      },
    }
    let server = fake_server()
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (op, body, until) => server.post(op, body, until),
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
  })
}

///|
async test "typed scheduling plans cannot be smuggled through assignment version five" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let base = action_assignment([test_step("check", "echo must-not-run")])
    let assignment = {
      ..base,
      version: 5,
      job: { ..base.job, matrix: { "os": Json::string("linux") }, },
    }
    try
      ignore(validate_assignment(assignment, test_options(launcher, workspace)))
    catch {
      InvalidConfiguration(_) => ()
      err => raise err
    } noraise {
      _ => fail("legacy assignment accepted scheduling context")
    }
  })
}

///|
async test "rejected dataflow outputs report failure without replaying execution or ambiguous completion" {
  @test_support.with_runner_workspace((root, launcher, _) => {
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    for rejection in [400, 409, 0] {
      let workspace = root + "/rejected-" + rejection.to_string()
      @fs.mkdir(workspace)
      let base = action_assignment([])
      let assignment = {
        ..base,
        version: @protocol.assignment_version,
        job: {
          ..base.job,
          steps: [test_step("once", "printf x >> executed")],
          outputs: { "value": "published-value" },
        },
      }
      let server = fake_server()
      let completions : Array[@protocol.CompleteRequest] = []
      let report = execute_assignment(
        validate_assignment(assignment, test_options(launcher, workspace)),
        (operation, body, until) => {
          if operation == "complete" {
            let request : @protocol.CompleteRequest = @json.from_json(body)
            completions.push(request)
            if completions.length() == 1 {
              assert_eq(request.conclusion, "success")
              assert_eq(request.outputs.get("value"), Some("published-value"))
              if rejection == 0 {
                raise TransportFailure
              }
              raise Rejected(rejection)
            }
            assert_true(request.outputs.is_empty())
            assert_eq(request.conclusion, "failure")
          }
          server.post(operation, body, until)
        },
        action_node=node_result.stdout_text().trim().to_owned(),
        action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
      )
      assert_eq(report.reported, rejection == 400)
      assert_eq(
        report.conclusion,
        if rejection == 400 {
          "failure"
        } else {
          "success"
        },
      )
      assert_eq(completions.length(), if rejection == 400 { 2 } else { 1 })
      assert_eq(@fs.read_text(workspace + "/repository/executed"), "x")
    }
  })
}

///|
async test "implicit checkout uses the server archive and preserves source tags" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let source = root + "/source"
    assert_eq(@process.run("git", ["init", "-q", source]).exit_code, 0)
    @fs.write_text(source + "/README.md", "pinned\n")
    @fs.write_text(
      source + "/.gitattributes",
      "ignored.txt export-ignore\nversion.txt export-subst\n",
    )
    @fs.write_text(source + "/ignored.txt", "excluded\n")
    @fs.write_text(
      source + "/version.txt",
      "$Format:%H$\n$Format:%(describe:tags)$\n",
    )
    @fs.symlink(target="README.md", source + "/readme-link")
    assert_eq(
      @process.run("git", [
        "-C", source, "add", ".gitattributes", "README.md", "readme-link", "ignored.txt",
        "version.txt",
      ]).exit_code,
      0,
    )
    assert_eq(
      @process.run("git", [
        "-C",
        source,
        "update-index",
        "--add",
        "--cacheinfo",
        "160000," + "b".repeat(40) + ",submodule",
      ]).exit_code,
      0,
    )
    assert_eq(
      @process.run("git", [
        "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com",
        "-c", "commit.gpgsign=false", "commit", "-q", "-m", "Pinned source",
      ]).exit_code,
      0,
    )
    let stdout_result = @process.run(
      "git",
      ["-C", source, "rev-parse", "HEAD"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = stdout_result.exit_code
    assert_eq(code, 0)
    assert_eq(@process.run("git", ["-C", source, "tag", "v1.2.3"]).exit_code, 0)
    let archive_file = root + "/fixture.tar.gz"
    assert_eq(
      @process.run("git", [
        "-C",
        source,
        "archive",
        "--format=tar.gz",
        "--output=" + archive_file,
        "HEAD",
      ]).exit_code,
      0,
    )
    let assignment = {
      ..action_assignment([
        test_step(
          "verify",
          (
            #|test -L readme-link
            #|test "$(cat readme-link)" = pinned
            #|test -d submodule
            #|test -z "$(ls -A submodule)"
            #|test ! -e ignored.txt
            #|test "$(sed -n '1p' version.txt)" = "$GITHUB_SHA"
            #|test "$(sed -n '2p' version.txt)" = v1.2.3
            #|test ! -e .git
            #|touch verified
          ),
        ),
      ]),
      version: @protocol.assignment_version,
      commit_sha: stdout_result.stdout_text().trim().to_owned(),
    }
    let server = fake_server()
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = node_result.exit_code
    assert_eq(code, 0)
    let report = execute_assignment(
      validate_assignment(assignment, test_options(launcher, workspace)),
      (operation, body, until) => server.post(operation, body, until),
      source=() => raise Rejected(400),
      implicit_source=path => {
        @fs.write_binary(path, @fs.read_binary(archive_file))
      },
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(
      report.conclusion,
      "success",
      msg=server.logs.map(log => log.text).join(""),
    )
    assert_true(@fs.exists(workspace + "/repository/verified"))
  })
}

///|
fn action_assignment(steps : Array[@protocol.StepPlan]) -> @protocol.Assignment {
  let base = test_assignment(steps)
  { ..base, job: { ..base.job, reports: true, }, }
}
