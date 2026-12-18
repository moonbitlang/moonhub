///|
#derive(Eq, Debug)
pub struct StepExitCode(Int32)

///|
pub fn StepExitCode::new(code : Int32) -> StepExitCode raise Failure {
  guard code >= -255 && code <= 255 && code != 0 else {
    raise Failure::Failure("expected a nonzero process exit code")
  }
  StepExitCode(code)
}

///|
#derive(Eq, Debug)
pub(all) enum StepOutcome {
  Success
  Failure(StepExitCode)
  TimedOut(StepExitCode)
  Cancelled(StepExitCode)
  Skipped
}

///|
/// Only the coordinator may record a lost step.
#derive(Eq, Debug)
pub(all) enum StepUpdate {
  Running
  Finished(StepOutcome)
}

///|
#derive(Eq, Debug)
pub(all) enum StepProgress {
  Pending
  Reported(StepUpdate)
  Lost
}

///|
pub fn StepProgress::parse(state : String, code : Int32) -> StepProgress? {
  if code == 0 {
    return match state {
      "pending" => Some(Pending)
      "running" => Some(Reported(Running))
      "success" => Some(Reported(Finished(Success)))
      "skipped" => Some(Reported(Finished(Skipped)))
      _ => None
    }
  }
  let exit = StepExitCode::new(code) catch { _ => return None }
  match state {
    "failure" => Some(Reported(Finished(Failure(exit))))
    "timed_out" => Some(Reported(Finished(TimedOut(exit))))
    "cancelled" => Some(Reported(Finished(Cancelled(exit))))
    "lost" if code == -1 => Some(Lost)
    _ => None
  }
}

///|
pub fn StepProgress::state(self : StepProgress) -> String {
  match self {
    Pending => "pending"
    Lost => "lost"
    Reported(Running) => "running"
    Reported(Finished(Success)) => "success"
    Reported(Finished(Failure(_))) => "failure"
    Reported(Finished(TimedOut(_))) => "timed_out"
    Reported(Finished(Cancelled(_))) => "cancelled"
    Reported(Finished(Skipped)) => "skipped"
  }
}

///|
pub fn StepProgress::exit_code(self : StepProgress) -> Int32 {
  match self {
    Pending | Reported(Running | Finished(Success | Skipped)) => 0
    Reported(Finished(Failure(code) | Cancelled(code) | TimedOut(code))) =>
      code.0
    Lost => -1
  }
}

///|
#derive(Debug)
pub(all) struct StepRequest {
  version : Int32
  step_id : String
  report : StepUpdate
}

///|
#derive(Debug)
pub(all) struct StepState {
  step_id : String
  progress : StepProgress
}

///|
#derive(ToJson, FromJson)
priv struct StepWire {
  step_id : String
  state : String
  exit_code : Int32
}

///|
#derive(ToJson, FromJson)
priv struct StepRequestWire {
  version : Int32
  step_id : String
  state : String
  exit_code : Int32
}

///|
pub impl ToJson for StepRequest with fn to_json(self) {
  let progress : StepProgress = Reported(self.report)
  ToJson::to_json(StepRequestWire::{
    version: self.version,
    step_id: self.step_id,
    state: progress.state(),
    exit_code: progress.exit_code(),
  })
}

///|
pub impl @json.FromJson for StepRequest with fn from_json(json, path) {
  let wire : StepRequestWire = @json.from_json(json, path~)
  guard StepProgress::parse(wire.state, wire.exit_code)
    is Some(Reported(report)) else {
    raise path.error("invalid step report")
  }
  { version: wire.version, step_id: wire.step_id, report, }
}

///|
pub impl ToJson for StepState with fn to_json(self) {
  ToJson::to_json(StepWire::{
    step_id: self.step_id,
    state: self.progress.state(),
    exit_code: self.progress.exit_code(),
  })
}

///|
pub impl @json.FromJson for StepState with fn from_json(json, path) {
  let wire : StepWire = @json.from_json(json, path~)
  guard StepProgress::parse(wire.state, wire.exit_code) is Some(progress) else {
    raise path.error("invalid step state")
  }
  { step_id: wire.step_id, progress, }
}

///|
test "runner reports cannot claim coordinator states or conflicting exit codes" {
  for
    (state, exit_code) in [
      ("pending", 0),
      ("lost", -1),
      ("running", 1),
      ("success", 1),
      ("skipped", -1),
      ("failure", 0),
      ("failure", 256),
      ("unknown", 0),
    ] {
    let wire : StepRequestWire = {
      version: 1,
      step_id: "build",
      state,
      exit_code,
    }
    assert_true(
      (Some((@json.from_json(ToJson::to_json(wire)) : StepRequest)) catch {
        _ => None
      })
      is None,
    )
  }
  let exit = StepExitCode::new(-1)
  for
    report in [
      StepUpdate::Running,
      Finished(Success),
      Finished(Skipped),
      Finished(TimedOut(exit)),
      Finished(Cancelled(exit)),
      Finished(Failure(exit)),
    ] {
    let request : StepRequest = { version: 1, step_id: "build", report, }
    let restored : StepRequest = @json.from_json(ToJson::to_json(request))
    assert_true(restored.report == report)
  }
}
