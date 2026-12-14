///|
async test "native action execution preserves environment secrets output state and posts across processes" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let source_dir = root + "/source"
    let action = source_dir + "/.github/actions/fixture"
    @fs.mkdir(action, recursive=true)
    @fs.write_file(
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
    @fs.write_file(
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
    @fs.write_file(
      action + "/post.cjs",
      (
        #|require('fs').writeFileSync(process.env.GITHUB_WORKSPACE + '/post', process.env.STATE_saved);
      ),
    )
    let archive = root + "/source.tar"
    assert_eq(
      @process.run("tar", ["-cf", archive, "-C", source_dir, ".github"]),
      0,
    )
    let bytes = @fs.read_file(archive).binary()
    let fixture = {
      ..test_step("action", "", shell=""),
      uses: "./.github/actions/fixture",
      remote: true,
      inputs: {
        "access-token": "",
        "ref-label": "${{ secrets.NOT_RECURSIVE }}",
      },
      env: { "EXPORTED": "workflow" },
      secret_env: { "INPUT_ACCESS-TOKEN": "ACCESS_TOKEN" },
    }
    let assignment = {
      ..test_assignment([
        fixture,
        {
          ..test_step(
            "after", "test \"$EXPORTED\" = action-value; test -f executed; test ! -f post; test \"$RESULT\" = ready; test -z \"${INPUT_ACCESS_TOKEN:-}\"",
          ),
          templates: { "env:RESULT": "${{ steps.action.outputs.result }}" },
          env: { "EXPORTED": "workflow" },
        },
      ]),
      version: @protocol.remote_assignment_version,
    }
    let server = fake_server()
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let runtime = @fs.realpath("runner/actions/runtime.mjs")
    let report = execute_assignment(
      assignment,
      {
        ..test_options(launcher, workspace),
        server: "https://moonhub.example",
      },
      (operation, body, until) => server.post(operation, body, until),
      source=() => bytes,
      action_node=node.text().trim().to_owned(),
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
    assert_eq(report.steps.map(step => step.state), ["success", "success"])
    assert_eq(
      @fs.read_file(workspace + "/repository/post").text(),
      "cleanup-value",
    )
    assert_true(@fs.exists(workspace + "/.home/.moon"))
    assert_true(
      !@fs.read_file(workspace + "/.tmp/state.json")
      .text()
      .contains("issued-value"),
    )
  })
}

///|
async test "native runtime continues status cleanup after failure and reports skipped steps" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let assignment = {
      ..test_assignment([
        test_step("fail", "exit 7"),
        test_step("skipped", "touch must-not-run"),
        {
          ..test_step("failure", "touch failure-cleanup"),
          templates: { "if": "failure()" },
        },
        {
          ..test_step("always", "touch always-cleanup"),
          templates: { "if": "always()" },
        },
      ]),
      version: @protocol.remote_assignment_version,
    }
    let server = fake_server()
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (operation, body, until) => server.post(operation, body, until),
      action_node=node.text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "failure")
    assert_true(report.reported)
    assert_eq(report.steps.map(step => step.state), [
      "failure", "skipped", "success", "success",
    ])
    assert_true(!@fs.exists(workspace + "/repository/must-not-run"))
    assert_true(@fs.exists(workspace + "/repository/failure-cleanup"))
    assert_true(@fs.exists(workspace + "/repository/always-cleanup"))
  })
}

///|
async test "release source exposes only the pinned tag and carries release event metadata" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let source = root + "/source"
    assert_eq(@process.run("git", ["init", "-q", source]), 0)
    assert_eq(
      @process.run("git", [
        "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com",
        "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "Release",
      ]),
      0,
    )
    let (code, stdout) = @process.collect_output_merged("git", [
      "-C", source, "rev-parse", "HEAD",
    ])
    assert_eq(code, 0)
    let sha = stdout.text().trim().to_owned()
    let bundle = root + "/source.bundle"
    assert_eq(
      @process.run("git", ["-C", source, "bundle", "create", bundle, "HEAD"]),
      0,
    )
    let checkout = if @env.get_env_var("MOONHUB_TEST_RELEASE_CHECKOUT") ==
      Some("1") {
      {
        ..test_step("checkout", "", shell=""),
        remote: true,
        uses: "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803",
      }
    } else {
      test_step(
        "checkout",
        (
          #|git init -q
          #|git fetch -q "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY" "+$GITHUB_REF:$GITHUB_REF"
          #|git checkout -q "$GITHUB_REF"
        ),
      )
    }
    let base = test_assignment([
      checkout,
      {
        ..test_step(
          "verify",
          (
            #|test "$GITHUB_REF" = refs/tags/v1.2.3
            #|test "$GITHUB_EVENT_NAME" = release
            #|test "$RELEASE_TAG" = v1.2.3
            #|test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
            #|test "$(git rev-parse "$GITHUB_REF^{commit}")" = "$GITHUB_SHA"
            #|test "$(git tag -l)" = v1.2.3
            #|grep -F '"action":"released"' "$GITHUB_EVENT_PATH"
          ),
        ),
        templates: {
          "if": "github.event_name == 'release'",
          "env:RELEASE_TAG": "${{ github.event.release.tag_name }}",
        },
      },
    ])
    let assignment = {
      ..base,
      version: @protocol.release_assignment_version,
      commit_sha: sha,
      job: {
        ..base.job,
        api_permissions: 1,
        context: { "event_name": "release", "ref": "refs/tags/v1.2.3" },
        event: { "action": "released", "release": { "tag_name": "v1.2.3" } },
      },
    }
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let server = fake_server(dataflow=true)
    let report = execute_assignment(
      assignment,
      {
        ..test_options(launcher, workspace),
        server: "https://moonhub.example",
      },
      (operation, body, until) => server.post(operation, body, until),
      bundle=() => @fs.read_file(bundle).binary(),
      api=_ => { token: "f".repeat(64), },
      action_node=node.text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(
      report.conclusion,
      "success",
      msg=server.logs.map(log => log.text).join(""),
    )
    assert_true(report.reported)
    assert_eq(report.steps.map(step => step.state), ["success", "success"])
  })
}

///|
async test "native cancellation stops action runtime child process groups" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let assignment = {
      ..test_assignment([
        {
          ..test_step("sleep", "sleep 20; touch survivor"),
          templates: { "if": "always()" },
        },
      ]),
      version: @protocol.remote_assignment_version,
    }
    let server = fake_server(cancel_after=2)
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (operation, body, until) => server.post(operation, body, until),
      action_node=node.text().trim().to_owned(),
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
    @fs.write_file(source_dir + "/README.md", "pinned")
    let archive = root + "/source.tar"
    assert_eq(
      @process.run("tar", ["-cf", archive, "-C", source_dir, "README.md"]),
      0,
    )
    let bytes = @fs.read_file(archive).binary()
    let assignment = {
      ..test_assignment([
        setup_step("setup", "nightly"),
        { ..test_step("checkout", "", shell=""), uses: "moonhub/checkout@v1", },
        {
          ..test_step(
            "after",
            (
              #|test -f README.md
              #|test "$MOON_HOME" = "$HOME/moonbit-0"
              #|test "$(moon version --all)" = nightly
            ),
          ),
          templates: { "if": "success()" },
        },
      ]),
      version: @protocol.remote_assignment_version,
    }
    let server = fake_server()
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (operation, body, until) => server.post(operation, body, until),
      source=() => bytes,
      moonbit_installer=() => @utf8.encode(fixture_installer),
      action_node=node.text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
    assert_true(report.steps.all(step => step.state == "success"))
    assert_true(@fs.exists(workspace + "/.home/moonbit-0/bin/moon"))
  })
}

///|
async test "contents none jobs do not fetch source or expose a source token" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let base = test_assignment([
      test_step("check", "test -z \"$TOKEN\"; echo no-source"),
    ])
    let assignment = {
      ..base,
      version: @protocol.remote_assignment_version,
      job: {
        ..base.job,
        contents_read: false,
        id_token_write: false,
        api_permissions: 0,
        steps: [
          {
            ..base.job.steps[0],
            templates: { "env:TOKEN": "${{ github.token }}" },
          },
        ],
      },
    }
    let server = fake_server()
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (operation, body, until) => server.post(operation, body, until),
      source=() => fail("unexpected source"),
      bundle=() => fail("unexpected bundle"),
      action_node=node.text().trim().to_owned(),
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
  validate_runner_environment(
    ["self-hosted", "linux", "x64", "debian-12-slim"],
    "ID=debian\nVERSION_ID=12",
    "x86_64",
  )
  validate_runner_environment(
    ["self-hosted", "linux", "x64", "ubuntu-slim"],
    "ID=ubuntu\nVERSION_ID=24.04",
    "x86_64",
  )
  let labels = ["self-hosted", "linux", "x64", "ubuntu-24.04-slim"]
  validate_runner_environment(
    labels, "ID=ubuntu\nVERSION_ID=\"24.04\"\n", "x86_64",
  )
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
    let base = test_assignment([
      {
        ..test_step(
          "matrix", "test \"$TARGET\" = native; test \"$INDEX\" = 0; test \"$JOB\" = build",
        ),
        templates: {
          "env:TARGET": "${{ matrix.target }}",
          "env:INDEX": "${{ strategy.job-index }}",
          "env:JOB": "${{ github.job }}",
        },
      },
    ])
    let assignment = {
      ..base,
      version: @protocol.scheduling_assignment_version,
      job: {
        ..base.job,
        id: "build",
        matrix: { "target": Json::string("native") },
        strategy: { "job-index": ToJson::to_json(0) },
      },
    }
    let server = fake_server()
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (op, body, until) => server.post(op, body, until),
      action_node=node.text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(report.conclusion, "success")
    assert_true(report.reported)
  })
}

///|
async test "typed scheduling plans cannot be smuggled through assignment version five" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let base = test_assignment([test_step("check", "echo must-not-run")])
    let assignment = {
      ..base,
      version: @protocol.remote_assignment_version,
      job: { ..base.job, matrix: { "os": Json::string("linux") }, },
    }
    try
      ignore(validate_options(assignment, test_options(launcher, workspace)))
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
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    for rejection in [400, 409, 0] {
      let workspace = root + "/rejected-" + rejection.to_string()
      @fs.mkdir(workspace)
      let base = test_assignment([])
      let assignment = {
        ..base,
        version: @protocol.dataflow_assignment_version,
        job: {
          ..base.job,
          steps: [test_step("once", "printf x >> executed")],
          outputs: { "value": "published-value" },
        },
      }
      let server = fake_server()
      let completions : Array[@protocol.CompleteRequest] = []
      let report = execute_assignment(
        assignment,
        test_options(launcher, workspace),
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
            guard body is Object(fields) else { fail("invalid completion") }
            ignore(fields.remove("outputs"))
          }
          server.post(operation, body, until)
        },
        action_node=node.text().trim().to_owned(),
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
      assert_eq(@fs.read_file(workspace + "/repository/executed").text(), "x")
    }
  })
}

///|
async test "implicit checkout uses the server archive and preserves source tags" {
  @test_support.with_runner_workspace((root, launcher, workspace) => {
    let source = root + "/source"
    assert_eq(@process.run("git", ["init", "-q", source]), 0)
    @fs.write_file(source + "/README.md", "pinned\n")
    @fs.write_file(
      source + "/.gitattributes",
      "ignored.txt export-ignore\nversion.txt export-subst\n",
    )
    @fs.write_file(source + "/ignored.txt", "excluded\n")
    @fs.write_file(
      source + "/version.txt",
      "$Format:%H$\n$Format:%(describe:tags)$\n",
    )
    @fs.symlink(target="README.md", source + "/readme-link")
    assert_eq(
      @process.run("git", [
        "-C", source, "add", ".gitattributes", "README.md", "readme-link", "ignored.txt",
        "version.txt",
      ]),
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
      ]),
      0,
    )
    assert_eq(
      @process.run("git", [
        "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com",
        "-c", "commit.gpgsign=false", "commit", "-q", "-m", "Pinned source",
      ]),
      0,
    )
    let (code, stdout) = @process.collect_output_merged("git", [
      "-C", source, "rev-parse", "HEAD",
    ])
    assert_eq(code, 0)
    let bundle_file = root + "/fixture.bundle"
    assert_eq(
      @process.run("git", [
        "-C", source, "bundle", "create", bundle_file, "HEAD",
      ]),
      0,
    )
    assert_eq(@process.run("git", ["-C", source, "tag", "v1.2.3"]), 0)
    let archive_file = root + "/fixture.tar.gz"
    assert_eq(
      @process.run("git", [
        "-C",
        source,
        "archive",
        "--format=tar.gz",
        "--output=" + archive_file,
        "HEAD",
      ]),
      0,
    )
    let assignment = {
      ..test_assignment([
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
      version: @protocol.remote_assignment_version,
      commit_sha: stdout.text().trim().to_owned(),
    }
    let server = fake_server()
    let (code, node) = @process.collect_output_merged("node", [
      "-p", "process.execPath",
    ])
    assert_eq(code, 0)
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (operation, body, until) => server.post(operation, body, until),
      source=() => raise Rejected(400),
      implicit_source=path => {
        @fs.write_file(path, @fs.read_file(archive_file).binary())
      },
      bundle=() => @fs.read_file(bundle_file).binary(),
      action_node=node.text().trim().to_owned(),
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
async test "source bundle rejection reports a failed job before executing steps" {
  @test_support.with_runner_workspace((root, launcher, _) => {
    for
      rejection in [300, 400, 403, 404, 408, 413, 422, 425, 429, 500, 401, 409] {
      let workspace = root + "/source-rejected-" + rejection.to_string()
      @fs.mkdir(workspace)
      let assignment = {
        ..test_assignment([test_step("never", "touch executed")]),
        version: @protocol.remote_assignment_version,
      }
      let server = fake_server()
      let report = execute_assignment(
        assignment,
        test_options(launcher, workspace),
        (operation, body, until) => server.post(operation, body, until),
        bundle=() => raise Rejected(rejection),
      )
      let fenced = rejection < 400 ||
        rejection >= 500 ||
        [401, 408, 409, 425, 429].contains(rejection)
      assert_eq(report.conclusion, if fenced { "lost" } else { "failure" })
      assert_eq(report.reported, !fenced)
      assert_true(report.steps.all(step => step.state == "skipped"))
      assert_false(@fs.exists(workspace + "/repository/executed"))
      if !fenced {
        assert_true(
          server.logs.any(log => {
            log.stream == "stderr" &&
            log.text.contains("source bundle request rejected") &&
            log.text.contains(rejection.to_string())
          }),
        )
      }
    }
    let workspace = root + "/source-service-failure"
    @fs.mkdir(workspace)
    let assignment = {
      ..test_assignment([test_step("never", "touch executed")]),
      version: @protocol.remote_assignment_version,
    }
    let server = fake_server()
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (operation, body, until) => server.post(operation, body, until),
      bundle=() => {
        raise ServiceFailure(
          400, "source bundle preparation failed while attempting to fetch pinned source",
        )
      },
    )
    assert_eq(report.conclusion, "failure")
    assert_true(
      server.logs.any(log => {
        log.stream == "stderr" &&
        log.text.contains("source bundle service failed (HTTP 400)") &&
        log.text.contains(
          "source bundle preparation failed while attempting to fetch pinned source",
        )
      }),
    )
  })
}

///|
async test "source bundle download timeout is recorded before any workflow step runs" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let assignment = {
      ..test_assignment([test_step("never", "touch executed")]),
      version: @protocol.remote_assignment_version,
    }
    let server = fake_server()
    let report = execute_assignment(
      assignment,
      test_options(launcher, workspace),
      (operation, body, until) => server.post(operation, body, until),
      bundle=() => {
        @async.with_timeout(0, () => {
          @async.sleep(60000)
          b""
        })
      },
    )
    assert_eq(report.conclusion, "failure")
    assert_true(report.reported)
    assert_true(report.steps.all(step => step.state == "skipped"))
    assert_false(@fs.exists(workspace + "/repository/executed"))
    assert_true(
      server.logs.any(log => {
        log.step_id.is_empty() &&
        log.stream == "stderr" &&
        log.text.contains("source bundle download timed out")
      }),
    )
  })
}
