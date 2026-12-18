///|
test "stored run state requires exactly one valid conclusion on completion" {
  assert_true(decode_run_state("queued", None) is Queued)
  assert_true(decode_run_state("running", None) is Running)
  assert_true(decode_run_state("completed", Some("lost")) is Completed(Lost))
  for
    (status, conclusion) in [
      ("queued", Some("success")),
      ("running", Some("failure")),
      ("completed", None),
      ("completed", Some("skipped")),
      ("unknown", None),
    ] {
    assert_true(
      (Some(decode_run_state(status, conclusion)) catch { _ => None }) is None,
    )
  }
}

///|
test "review history accepts cancellation but review commands do not" {
  assert_true(@v1.ReviewOutcome::parse("cancelled") is Cancelled)
  assert_true(
    (Some(@v1.DeploymentDecision::parse("cancelled")) catch { _ => None })
    is None,
  )
  assert_true(
    (Some(@v1.ReviewOutcome::parse("pending")) catch { _ => None }) is None,
  )
  assert_true(@v1.DeploymentState::parse("pending") is Pending)
  assert_true(decode_reviewers("[]").is_empty())
  assert_eq(decode_reviewers(ToJson::to_json([2L, 3L]).stringify())[1].0, 3L)
}
