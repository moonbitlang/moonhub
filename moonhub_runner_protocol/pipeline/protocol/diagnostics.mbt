///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) enum DiagnosticSource {
  Executor
  Worker
}

///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) enum DiagnosticKind {
  ProcessExit
  StepTimeout
  JobTimeout
  CheckoutTimeout
  Transport
  HttpRejected
  MalformedResponse
  LeaseLost
  LogLimit
  SequenceConflict
  Internal
  CleanupFailed
  MissingCompletion
  InvalidCompletion
  Unconfirmed
  Watchdog
  HostFailure
  GuestFailure
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct Diagnostic {
  source : DiagnosticSource
  event_id : Int32
  phase : String
  kind : DiagnosticKind
  step_id : String
  platform : String?
  shell : String?
  exit_code : Int32?
  task_result : Int32?
  status : Int32?
  retries : Int32?
  elapsed_ms : Int32?
  limit_ms : Int32?
  heartbeat_age_ms : Int32?
  remaining_ms : Int32?
  sequence : Int32?
  outcome : String?
}

///|
pub fn Diagnostic::new(
  source : DiagnosticSource,
  event_id : Int32,
  phase : String,
  kind : DiagnosticKind,
) -> Diagnostic {
  {
    source,
    event_id,
    phase,
    kind,
    step_id: "",
    platform: None,
    shell: None,
    exit_code: None,
    task_result: None,
    status: None,
    retries: None,
    elapsed_ms: None,
    limit_ms: None,
    heartbeat_age_ms: None,
    remaining_ms: None,
    sequence: None,
    outcome: None,
  }
}

///|
pub fn Diagnostic::valid(self : Diagnostic) -> Bool {
  self.event_id > 0 &&
  [
    "start", "checkout", "steps", "script", "action", "setup", "post", "heartbeat",
    "logs", "complete", "cleanup", "containers", "processes", "scratch", "dispatch",
    "executor", "isolation", "workspace", "launcher", "assignment", "runtime", "identity",
    "payload", "spawn", "secrets", "reports", "task",
  ].contains(self.phase) &&
  self.step_id.length() <= 256 &&
  (
    self.platform is None ||
    ["windows-x64", "linux-x64", "macos-arm64", "macos-x64", "linux-arm64"].contains(
      self.platform.unwrap(),
    )
  ) &&
  (
    self.shell is None ||
    ["bash", "sh", "pwsh", "cmd", "node"].contains(self.shell.unwrap())
  ) &&
  (
    self.outcome is None ||
    ["success", "failure", "lost", "timed_out", "cancelled"].contains(
      self.outcome.unwrap(),
    )
  ) &&
  !(self.sequence is Some(n) && n.to_int64() > max_log_chunks) &&
  !(self.remaining_ms is Some(n) && n.to_int64() > lease_ms) &&
  !(self.limit_ms is Some(n) && (n == 0 || n > 360 * 60000 + 90000)) &&
  !(self.status is Some(n) && (n < 100 || n > 599)) &&
  [
    self.retries,
    self.elapsed_ms,
    self.limit_ms,
    self.heartbeat_age_ms,
    self.remaining_ms,
    self.sequence,
  ].all(n => n.unwrap_or(0) >= 0) &&
  (self.kind != ProcessExit || self.exit_code.unwrap_or(0) != 0)
}

///|
#derive(Debug, ToJson, FromJson)
pub(all) struct DiagnosticRequest {
  version : Int32
  execution_id : String?
  event : Diagnostic
}
