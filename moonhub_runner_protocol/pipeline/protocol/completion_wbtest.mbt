///|
test "runner completion retains step states and supports early runners" {
  let legacy : RunnerCompletion = @json.from_json({
    "reported": true,
    "conclusion": "success",
    "extra": 1,
  })
  assert_true(legacy.steps.is_empty())
  let report : RunnerCompletion = {
    reported: false,
    conclusion: "failure",
    steps: [{ step_id: "test", state: "failure", exit_code: 3, }],
  }
  let decoded : RunnerCompletion = @json.from_json(report.to_json())
  assert_true(!decoded.reported)
  assert_eq(decoded.steps[0].exit_code, 3)
  let invalid : RunnerCompletion? = Some(
    @json.from_json({ "reported": true, "conclusion": "success", "steps": null }),
  ) catch {
    _ => None
  }
  assert_true(invalid is None)
}
