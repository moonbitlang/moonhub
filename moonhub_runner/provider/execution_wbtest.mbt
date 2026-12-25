///|
test "worker retains signed status and accepts only bounded structured completion diagnostics" {
  for
    (text, kind) in [
      ("", @protocol.DiagnosticKind::MissingCompletion),
      ("secret stderr", InvalidCompletion),
      ("{}", InvalidCompletion),
    ] {
    let events = []
    try check_completion(text, -1073741819, events) catch {
      CleanupFailure => ()
      err => raise err
    } noraise {
      _ => fail("accepted broken completion")
    }
    assert_true(events[0].kind == kind)
    assert_eq(events[0].exit_code, Some(-1073741819))
    assert_false(ToJson::to_json(events).stringify().contains("secret"))
  }
  let event = @protocol.Diagnostic::new(Executor, 3, "heartbeat", Transport)
  let cleanup = {
    ..@protocol.Diagnostic::new(Executor, 4, "containers", CleanupFailed),
    outcome: Some("lost"),
    exit_code: Some(2),
  }
  let report : @protocol.RunnerCompletion = {
    reported: false,
    steps: [],
    conclusion: "lost",
    diagnostics: Some([event, cleanup, { ..event, phase: "secret", }]),
  }
  let body : Json = {
    "executor_code": 2,
    "task_result": -1073741819,
    "completion": report.to_json(),
  }
  let events = []
  try check_completion(body.stringify(), 0, events, windows=true) catch {
    CleanupFailure => ()
    err => raise err
  } noraise {
    _ => fail("accepted unconfirmed completion")
  }
  assert_eq(events.length(), 3)
  assert_eq(events[0].event_id, 3)
  assert_true(events[1].kind is CleanupFailed)
  assert_eq(events[1].outcome, Some("lost"))
  assert_true(events[2].kind is Unconfirmed)
  assert_eq(events[2].task_result, Some(-1073741819))
  let guest = []
  try
    check_completion(
      "{\"error\":\"isolation\",\"executor_code\":3}",
      2,
      guest,
      guest=true,
    )
  catch {
    CleanupFailure => ()
    err => raise err
  } noraise {
    _ => fail("accepted guest failure")
  }
  assert_eq(guest[0].phase, "isolation")
  assert_eq(guest[0].exit_code, Some(3))
}
