///|
#derive(Eq)
priv enum StepOutcome {
  Success
  Failure
  TimedOut
  Cancelled
  Skipped
  Lost
}

///|
#derive(Eq)
priv enum StepProgress {
  Pending
  Running
  Finished(StepOutcome)
}

///|
fn StepProgress::parse(state : String) -> StepProgress raise {
  match state {
    "pending" => Pending
    "running" => Running
    "success" => Finished(Success)
    "failure" => Finished(Failure)
    "timed_out" => Finished(TimedOut)
    "cancelled" => Finished(Cancelled)
    "skipped" => Finished(Skipped)
    "lost" => Finished(Lost)
    _ => raise @domain.BadRequest(message="invalid step state or exit code")
  }
}

///|
fn StepProgress::storage_state(self : StepProgress) -> String {
  match self {
    Pending => "pending"
    Running => "running"
    Finished(Success) => "success"
    Finished(Failure) => "failure"
    Finished(Cancelled) => "cancelled"
    Finished(TimedOut) => "timed_out"
    Finished(Skipped) => "skipped"
    Finished(Lost) => "lost"
  }
}

///|
// A successful attempt cannot imply a successful step without a report.
// Only the coordinator may record a lost execution.
async fn finish_interrupted_steps(
  tx : @database.DbTransaction,
  id : AttemptId,
  conclusion : String,
  now : Int64,
) -> Unit {
  let running : StepProgress = match StepProgress::parse(conclusion) {
    Finished(Success) | Finished(Lost) => Finished(Lost)
    Finished(TimedOut) => Finished(TimedOut)
    Finished(Failure) => Finished(Failure)
    Finished(Cancelled) => Finished(Cancelled)
    Pending | Running | Finished(Skipped) => raise InvalidRecord
  }
  let _ = tx.execute(
    "UPDATE pipeline_step SET state = CASE WHEN state='running' THEN ? ELSE 'skipped' END, exit_code = CASE WHEN state='running' THEN -1 ELSE exit_code END, finished_at_ms = COALESCE(finished_at_ms, ?) WHERE attempt_id = ? AND state IN ('running','pending')",
    params=[running.storage_state(), now, id],
  )
}

///|
fn reported_step(state : String, code : Int32) -> StepProgress raise {
  let progress = StepProgress::parse(state)
  guard code >= -255 && code <= 255 else {
    raise @domain.BadRequest(message="invalid step state or exit code")
  }
  match progress {
    Pending | Finished(Lost) =>
      raise @domain.BadRequest(message="invalid step state or exit code")
    Finished(Success) if code != 0 =>
      raise @domain.BadRequest(
        message="successful step requires exit code zero",
      )
    _ => progress
  }
}

///|
test "server-only and invalid step reports" {
  for
    (state, code) in [
      ("pending", 0),
      ("lost", -1),
      ("success", 1),
      ("failure", 256),
      ("unknown", 0),
    ] {
    try ignore(reported_step(state, code)) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid step report")
    }
  }
  assert_true(reported_step("timed_out", -1) is Finished(TimedOut))
}

///|
pub async fn Coordinator::update_step(
  self : Coordinator,
  id : Int64,
  token : String,
  request : @protocol.StepRequest,
) -> @protocol.LeaseState {
  check_version(request.version)
  let next = reported_step(request.state, request.exit_code)
  self.authenticate_attempt(id, token)
  ignore(self.expire_attempts())
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let row = load_live_attempt(tx, id, token, (self.clock)())
      guard (row.get_name("execution_id") : String?) is Some(_) else {
        raise Conflict("execution instance is not bound")
      }
      let step = tx.query_opt(
        "SELECT * FROM pipeline_step WHERE attempt_id = ? AND step_id = ? FOR UPDATE",
        params=[id, request.step_id],
      )
      guard step is Some(step) else {
        raise @domain.BadRequest(message="unknown step")
      }
      let current = StepProgress::parse(step.get_name("state"))
      if current == next &&
        (step.get_name("exit_code") : Int64) == request.exit_code.to_int64() {
        return lease_state(row, (self.clock)())
      }
      let ordinal : Int64 = step.get_name("ordinal")
      match (current, next) {
        (Pending, Running) => {
          guard (row.get_name("status") : String) == "running" &&
            (row.get_name("cancel_at_ms") : Int64?) is None &&
            tx.query_opt(
              "SELECT step_id FROM pipeline_step WHERE attempt_id = ? AND ordinal < ? AND state NOT IN ('success', 'failure', 'skipped') LIMIT 1",
              params=[id, ordinal],
            )
            is None else {
            raise Conflict("step cannot start")
          }
        }
        (Pending, Finished(Skipped)) => {
          guard (row.get_name("cancel_at_ms") : Int64?) is Some(_) ||
            tx.query_opt(
              "SELECT step_id FROM pipeline_step WHERE attempt_id = ? AND ordinal < ? AND state IN ('failure', 'timed_out', 'cancelled', 'lost') LIMIT 1",
              params=[id, ordinal],
            )
            is Some(_) else {
            raise Conflict("step cannot be skipped")
          }
        }
        (Running, Finished(Skipped)) if request.exit_code != 0 =>
          raise Conflict("step cannot be skipped")
        (Running, Finished(_)) => ()
        (_, Running) => raise Conflict("step cannot start")
        (_, Finished(Skipped)) => raise Conflict("step cannot be skipped")
        _ => raise Conflict("step has not started or already ended")
      }
      let state = next.storage_state()
      let _ = tx.execute(
        "UPDATE pipeline_step SET state = ?, exit_code = ?, started_at_ms = CASE WHEN ? = 'running' THEN COALESCE(started_at_ms, ?) ELSE started_at_ms END, finished_at_ms = CASE WHEN ? <> 'running' THEN COALESCE(finished_at_ms, ?) ELSE finished_at_ms END WHERE attempt_id = ? AND step_id = ?",
        params=[
          state,
          request.exit_code.to_int64(),
          state,
          (self.clock)(),
          state,
          (self.clock)(),
          id,
          request.step_id,
        ],
      )
      lease_state(row, (self.clock)())
    })
  })
}

///|
pub async fn Coordinator::read_steps(
  self : Coordinator,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : Int64,
  id : Int64,
) -> Array[@protocol.StepState] {
  let run = get_run(self.pool, actor, repo, number)
  self.pool.with_client(client => {
    guard client.query_opt(
        "SELECT a.id FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id = a.job_id WHERE a.id = ? AND j.run_id = ?",
        params=[id, run.id],
      )
      is Some(_) else {
      raise @domain.NotFound(message="attempt not found")
    }
    client
    .query_all(
      "SELECT * FROM pipeline_step WHERE attempt_id = ? ORDER BY ordinal",
      params=[id],
    )
    .map(row => {
      step_id: row.get_name("step_id"),
      state: row.get_name("state"),
      exit_code: (row.get_name("exit_code") : Int64).to_int(),
    })
  })
}
