///|
fn step_progress(row : @database.DbRow) -> @protocol.StepProgress raise {
  guard @protocol.StepProgress::parse(
      row.get_name("state"),
      (row.get_name("exit_code") : Int64).to_int(),
    )
    is Some(progress) else {
    raise InvalidRecord
  }
  progress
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
  let exit = @protocol.StepExitCode::new(-1)
  let running : @protocol.StepProgress = match conclusion {
    "success" | "lost" => Lost
    "timed_out" => Reported(Finished(TimedOut(exit)))
    "failure" => Reported(Finished(Failure(exit)))
    "cancelled" => Reported(Finished(Cancelled(exit)))
    _ => raise InvalidRecord
  }
  let _ = tx.execute(
    "UPDATE pipeline_step SET state = CASE WHEN state='running' THEN ? ELSE 'skipped' END, exit_code = CASE WHEN state='running' THEN -1 ELSE exit_code END, finished_at_ms = COALESCE(finished_at_ms, ?) WHERE attempt_id = ? AND state IN ('running','pending')",
    params=[running.state(), now, id],
  )
}

///|
pub async fn Coordinator::update_step(
  self : Coordinator,
  id : AttemptId,
  token : String,
  request : @protocol.StepRequest,
) -> @protocol.LeaseState {
  check_version(request.version)
  let next : @protocol.StepProgress = Reported(request.report)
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
      let current = step_progress(step)
      if current == next {
        return lease_state(row, (self.clock)())
      }
      let ordinal : Int64 = step.get_name("ordinal")
      match (current, request.report) {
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
        (Reported(Running), Finished(_)) => ()
        (_, Running) => raise Conflict("step cannot start")
        (_, Finished(Skipped)) => raise Conflict("step cannot be skipped")
        _ => raise Conflict("step has not started or already ended")
      }
      let state = next.state()
      let _ = tx.execute(
        "UPDATE pipeline_step SET state = ?, exit_code = ?, started_at_ms = CASE WHEN ? = 'running' THEN COALESCE(started_at_ms, ?) ELSE started_at_ms END, finished_at_ms = CASE WHEN ? <> 'running' THEN COALESCE(finished_at_ms, ?) ELSE finished_at_ms END WHERE attempt_id = ? AND step_id = ?",
        params=[
          state,
          next.exit_code().to_int64(),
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
  number : RunNumber,
  id : AttemptId,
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
      progress: step_progress(row),
    })
  })
}
