///|
async test "post status follows process exit even when the action result disagrees" {
  for
    (status, conclusion, expected) in [
      (0, "failure", "success"),
      (1, "success", "failure"),
    ] {
    @test_support.with_runner_workspace((root, launcher, workspace) => {
      let script = root + "/actions.cjs"
      @fs.write_text(
        script,
        (
          #|const fs = require('fs');
          #|const config = JSON.parse(fs.readFileSync(process.argv[2]));
          #|const post = config.phase === 'Post';
          $|fs.writeFileSync(config.result_file, JSON.stringify({conclusion:post ? '\{conclusion}' : 'success',outputs:{}}));
          $|process.exitCode = post ? \{status} : 0;
        ),
      )
      let server = fake_server(dataflow=true)
      let node_result = @process.run(
        "node",
        ["-p", "process.execPath"],
        stdout=Collect,
        stderr=DuplicateStdout,
      )
      let result = execute_assignment(
        validate_assignment(
          {
            ..action_assignment([test_step("action", "true")]),
            version: @protocol.assignment_version,
          },
          test_options(launcher, workspace),
        ),
        (op, body, until) => server.post(op, body, until),
        action_node=node_result.stdout_text().trim().to_owned(),
        action_runtime=script,
      )
      assert_eq(result.steps[0].progress.state(), "success")
      assert_eq(result.conclusion, expected)
    })
  }
}

///|
async test "failed action publishes its report before post" {
  @test_support.with_runner_workspace((_, launcher, workspace) => {
    let server = fake_server(dataflow=true)
    let reports : Array[@protocol.ReportRequest] = []
    let node_result = @process.run(
      "node",
      ["-p", "process.execPath"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let result = execute_assignment(
      validate_assignment(
        {
          ..action_assignment([
            test_step(
              "build", "echo failed >> \"$GITHUB_STEP_SUMMARY\"; exit 1",
            ),
          ]),
          version: @protocol.assignment_version,
        },
        test_options(launcher, workspace),
      ),
      (op, body, until) => {
        if op == "reports" {
          reports.push(@json.from_json(body))
        }
        server.post(op, body, until)
      },
      action_node=node_result.stdout_text().trim().to_owned(),
      action_runtime=@fs.realpath("runner/actions/runtime.mjs"),
    )
    assert_eq(result.conclusion, "failure")
    assert_eq(reports[0].report.revision, 1)
    assert_eq(reports[0].report.entries[0].summary.trim().to_owned(), "failed")
  })
}

///|
test "action result validates only negotiated fields for this phase" {
  let step = ActionResult::decode(
    { "conclusion": "skipped", "outputs": false, "report": 0 },
    post=false,
    reports=false,
  )
  assert_eq(step.conclusion, "skipped")
  assert_true(step.report is None && step.outputs is None)
  let post = ActionResult::decode(
    { "outputs": { "a": "b" } },
    post=true,
    reports=false,
  )
  assert_eq(post.outputs.unwrap()["a"], "b")
}
