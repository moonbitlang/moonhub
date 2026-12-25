///|
// Collect locally until all children have stopped. A diagnostic HTTP call must
// never delay cancellation or compete with a heartbeat or a log upload.
fn Runtime::record(
  self : Runtime,
  phase : String,
  kind : @protocol.DiagnosticKind,
  exit_code? : Int32,
  status? : Int32,
  limit_ms? : Int32,
  outcome? : String,
  retries? : Int32,
) -> Unit {
  if self.events.length() >= 64 {
    return
  }
  let now = monotonic_ms()
  let event = @protocol.Diagnostic::new(
    Executor,
    self.events.length() + 1,
    phase,
    kind,
  )
  self.events.push({
    ..event,
    platform: Some(@platform.os() + "-" + @platform.architecture()),
    step_id: self.current_step,
    shell: self.shell,
    exit_code,
    status,
    retries,
    limit_ms,
    outcome,
    elapsed_ms: Some(
      (now -
      (if kind is JobTimeout { self.started } else { self.phase_started })).to_int(),
    ),
    sequence: Some(self.sequence.to_int()),
    heartbeat_age_ms: self.heartbeat.map(t => (now - t).to_int()),
    remaining_ms: Some(Int64::max(0L, self.lease_until - now).to_int()),
  })
}

///|
fn Runtime::communication_error(
  self : Runtime,
  operation : String,
  err : Error,
) -> Unit {
  if @async.is_being_cancelled() {
    return
  }
  let (retries, last) = self.attempts.get(operation).unwrap_or((0, None))
  let status = match err {
    Rejected(n) | ServiceFailure(n, _) => Some(n)
    _ => last
  }
  let kind : @protocol.DiagnosticKind = match (operation, status, err) {
    ("logs", Some(413), _) => LogLimit
    ("logs", Some(409), _) => SequenceConflict
    (_, Some(_), _) => HttpRejected
    (_, _, InvalidResponse) => MalformedResponse
    (_, _, Stopped(_)) => LeaseLost
    _ => Transport
  }
  self.record(operation, kind, status?, retries~)
}

///|
async fn Runtime::send_pending(self : Runtime) -> Unit {
  guard self.send_event is Some(send) else { return }
  // The status deadline can move only by time spent waiting for uploads.
  // Adding the unused diagnostic budget bounds finalization to four seconds.
  let until = self.reporting_until + self.budget
  while self.sent < self.events.length() {
    let budget = Int64::min(self.budget, until - monotonic_ms())
    if budget <= 0L {
      break
    }
    let event = self.events[self.sent]
    self.sent += 1
    let start = monotonic_ms()
    @async.with_timeout(Int64::min(500L, budget).to_int(), () => {
      send({
        version: @protocol.version,
        execution_id: Some(self.execution_id),
        event,
      })
    }) catch {
      _ => ()
    }
    self.budget -= monotonic_ms() - start
    if @async.is_being_cancelled() {
      break
    }
  }
}

///|
// Only wait for diagnostics if the full remaining status window still fits.
// accept() already reserves a second before lease and job expiry.
async fn Runtime::wait_for_diagnostics(
  self : Runtime,
  pending? : @async.Task[Unit],
) -> Unit {
  if self.send_event is None || self.events.is_empty() {
    return
  }
  let start = monotonic_ms()
  let slack = Int64::min(self.lease_until, self.deadline) +
    1000L -
    self.reporting_until
  let wait = Int64::min(self.budget, slack)
  if wait <= 0L || start >= self.reporting_until {
    return
  }
  ignore(
    @async.with_timeout_opt(wait.to_int(), () => {
      if pending is Some(task) {
        task.wait()
      }
      // Step requests may have recorded additional failures in the meantime.
      self.send_pending()
    }),
  )
  self.reporting_until += Int64::min(wait, monotonic_ms() - start)
}

///|
fn Runtime::fallback(self : Runtime) -> Array[@protocol.Diagnostic]? {
  if self.events.is_empty() {
    return None
  }
  // Reserve stdout space for all step states. Retain the original failure
  // alongside the most recent cleanup and reporting errors.
  if self.events.length() <= 8 {
    return Some(self.events)
  }
  let events = [self.events[0]]
  events.append(self.events[self.events.length() - 7:].to_owned())
  Some(events)
}
