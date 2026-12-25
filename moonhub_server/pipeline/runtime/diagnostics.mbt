///|
fn format_exit(code : Int32, windows : Bool) -> String {
  if windows {
    let hex = code
      .reinterpret_as_uint()
      .to_string(radix=16)
      .to_upper()
      .pad_start(8, '0')
    "\{code} (0x\{hex})"
  } else {
    code.to_string()
  }
}

///|
fn diagnostic_text(event : @protocol.Diagnostic) -> String {
  let source = if event.source is Executor { "runner" } else { "worker" }
  let title = match event.kind {
    ProcessExit => "Step process exited with an error"
    StepTimeout => "Step timed out"
    JobTimeout => "Job timed out"
    CheckoutTimeout => "Checkout timed out"
    Transport => "Communication failed"
    HttpRejected => "Request rejected"
    MalformedResponse => "Invalid response"
    LeaseLost => "Execution lease lost"
    LogLimit => "Log limit reached"
    SequenceConflict => "Log sequence conflict"
    Internal => "Internal execution error"
    CleanupFailed => "Cleanup failed"
    MissingCompletion => "Executor exited without a completion report"
    InvalidCompletion => "Invalid executor completion report"
    Unconfirmed => "Executor completion was not confirmed"
    Watchdog => "Executor watchdog timed out"
    HostFailure => "Host script failed"
    GuestFailure => "Guest execution failed"
  }
  let lines = [title, "Phase: " + event.phase]
  if event.platform is Some(p) {
    lines.push("Platform: " + p)
  }
  if event.shell is Some(s) {
    lines.push("Shell: " + s)
  }
  if event.exit_code is Some(code) {
    lines.push(
      "Exit code: " + format_exit(code, event.platform == Some("windows-x64")),
    )
  }
  if event.task_result is Some(code) {
    lines.push("Scheduled Task result: " + format_exit(code, true))
  }
  if event.outcome is Some(s) {
    lines.push("Original result: " + s)
  }
  for
    (label, value) in [
      ("HTTP status", event.status),
      ("Retries", event.retries),
      ("Elapsed ms", event.elapsed_ms),
      ("Limit ms", event.limit_ms),
      ("Last successful heartbeat age ms", event.heartbeat_age_ms),
      ("Remaining lease ms", event.remaining_ms),
      ("Last confirmed log sequence", event.sequence),
    ] {
    if value is Some(n) {
      lines.push("\{label}: \{n}")
    }
  }
  lines.map(line => "[\{source}] \{line}\n").join("")
}

///|
async fn masked_diagnostic(
  tx : @database.DbTransaction,
  id : AttemptId,
  text : String,
  masks : Array[String],
) -> String {
  for delivery in @queries.log_secrets(tx, id) {
    masks.push_iter(secret_masks(delivery.value).iter())
  }
  mask_log(text, masks, complete=true).0
}

///|
pub async fn Coordinator::diagnostic(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.DiagnosticRequest,
) -> Unit {
  check_version(request.version)
  check_token(token)
  let event = request.event
  guard event.valid() else {
    raise @domain.BadRequest(message="invalid diagnostic")
  }
  self.pool.with_transaction(tx => {
    let worker = if request.execution_id is None {
      guard @queries.worker_id(tx, @identity.hash_token(token)) is Some(worker) else {
        raise @domain.Unauthorized(message="invalid worker credential")
      }
      Some(worker)
    } else {
      guard event.source is Executor else {
        raise @domain.Unauthorized(message="invalid diagnostic source")
      }
      ignore(attempt_row(tx, id, token))
      None
    }
    guard @queries.diagnostic_attempt(tx, id) is Some(row) &&
      (if worker is Some(_) {
        row.worker_id == worker
      } else {
        row.execution_id == request.execution_id
      }) else {
      raise @domain.Unauthorized(message="invalid diagnostic identity")
    }
    let now = (self.clock)()
    guard ["leased", "running"].contains(row.status) &&
      row.lease_until_ms.unwrap_or(0L) > now &&
      !(row.deadline_ms is Some(d) && d <= now) &&
      !(row.cancel_at_ms is Some(c) && c + @protocol.cancel_grace_ms <= now) else {
      raise Conflict("attempt is completed or expired")
    }
    let source = if event.source is Executor { "runner" } else { "worker" }
    let key = "diag:\{source}:\{event.event_id}"
    let (seen, count, bytes) = @queries.diagnostic_usage(tx, id, key)
    if seen {
      return
    }
    guard count < 64L else { raise LogLimit }
    let step = if event.step_id.is_empty() {
      @queries.active_step_id(tx, id)
    } else {
      guard @queries.current_step(tx, id, event.step_id) is Some(_) else {
        raise @domain.BadRequest(message="unknown diagnostic step")
      }
      event.step_id
    }
    let content = masked_diagnostic(tx, id, diagnostic_text(event), [token])
    guard bytes + @utf8.encode(content).length().to_int64() <= 65536L else {
      raise LogLimit
    }
    @queries.append_diagnostic(tx, id, step, content, key)
  })
}

///|
async fn record_expiry(
  tx : @database.DbTransaction,
  row : @queries.ExpiredAttempt,
  now : Int64,
  timed_out : Bool,
) -> Unit {
  let step = @queries.active_step_id(tx, row.id)
  let lease = row.lease_until_ms.unwrap_or(0L)
  let reason = if row.cancel_at_ms is Some(c) &&
    c + @protocol.cancel_grace_ms <= now &&
    c + @protocol.cancel_grace_ms <= lease {
    "Cancellation grace period ended"
  } else if timed_out {
    "Job deadline reached"
  } else if row.status == "leased" {
    "Startup lease expired"
  } else {
    "Execution lease expired"
  }
  let lines = [reason]
  if !step.is_empty() {
    lines.push("Last running step: " + step)
  }
  if row.lease_until_ms is Some(n) {
    lines.push("Lease until ms: \{n}")
  }
  if row.deadline_ms is Some(n) {
    lines.push("Job deadline ms: \{n}")
  }
  lines.push("Last confirmed log sequence: \{row.log_sequence}")
  lines.push("Completion report not received")
  let text = lines.map(line => "[coordinator] \{line}\n").join("")
  @queries.append_diagnostic(
    tx,
    row.id,
    step,
    masked_diagnostic(tx, row.id, text, []),
    "coordinator",
  )
}
