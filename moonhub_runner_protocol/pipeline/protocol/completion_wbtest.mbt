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
