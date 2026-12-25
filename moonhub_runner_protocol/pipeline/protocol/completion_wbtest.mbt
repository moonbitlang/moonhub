///|
test "runner completion requires explicit step states" {
  assert_true(
    (Some(
      (
        @json.from_json({ "reported": true, "conclusion": "success" }) :
        RunnerCompletion),
    ) catch {
      _ => None
    })
    is None,
  )
  let report : RunnerCompletion = {
    reported: false,
    diagnostics: None,
    conclusion: "failure",
    steps: [
      {
        step_id: "test",
        progress: Reported(Finished(Failure(StepExitCode::new(3)))),
      },
    ],
  }
  let decoded : RunnerCompletion = @json.from_json(report.to_json())
  assert_true(!decoded.reported)
  assert_eq(decoded.steps[0].progress.exit_code(), 3)
  let invalid : RunnerCompletion? = Some(
    @json.from_json({ "reported": true, "conclusion": "success", "steps": null }),
  ) catch {
    _ => None
  }
  assert_true(invalid is None)
}

///|
test "step and completion preserve signed DWORDs" {
  for
    code in [
      1, 255, -255, 256, 259, -256, -2146233082, -1073741819, -2147483648, 2147483647,
    ] {
    let report : StepUpdate = Finished(Failure(StepExitCode::new(code)))
    let request : StepRequest = { version, step_id: "build", report, }
    let decoded : StepRequest = @json.from_json(
      @json.parse(ToJson::to_json(request).stringify()),
    )
    let completion : RunnerCompletion = {
      reported: true,
      conclusion: "failure",
      steps: [{ step_id: "build", progress: Reported(decoded.report), }],
      diagnostics: None,
    }
    let result : RunnerCompletion = @json.from_json(
      @json.parse(completion.to_json().stringify()),
    )
    assert_eq(result.steps[0].progress.exit_code(), code)
  }
}
