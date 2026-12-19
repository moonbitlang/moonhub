///|
fn step_progress(row : @queries.StepRecord) -> @protocol.StepProgress raise {
  guard @protocol.StepProgress::parse(
      row.state,
      (row.exit_code : Int64).to_int(),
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
  let _ = @queries.cancel_steps(tx, running.state(), now, id)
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
      guard (row.execution_id : String?) is Some(_) else {
        raise Conflict("execution instance is not bound")
      }
      let step = @queries.current_step(tx, id, request.step_id)
      guard step is Some(step) else {
        raise @domain.BadRequest(message="unknown step")
      }
      let current = step_progress(step)
      if current == next {
        return lease_state(row, (self.clock)())
      }
      let ordinal : Int64 = step.ordinal
      match (current, request.report) {
        (Pending, Running) => {
          guard (row.status : String) == "running" &&
            (row.cancel_at_ms : Int64?) is None &&
            @queries.earlier_step(tx, id, ordinal) is None else {
            raise Conflict("step cannot start")
          }
        }
        (Pending, Finished(Skipped)) => {
          guard (row.cancel_at_ms : Int64?) is Some(_) ||
            @queries.running_step(tx, id, ordinal) is Some(_) else {
            raise Conflict("step cannot be skipped")
          }
        }
        (Reported(Running), Finished(_)) => ()
        (_, Running) => raise Conflict("step cannot start")
        (_, Finished(Skipped)) => raise Conflict("step cannot be skipped")
        _ => raise Conflict("step has not started or already ended")
      }
      let state = next.state()
      let _ = @queries.update_step(
        tx,
        state,
        next.exit_code().to_int64(),
        (self.clock)(),
        (self.clock)(),
        id,
        request.step_id,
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
    guard @queries.attempt_in_run(client, id, run.id) is Some(_) else {
      raise @domain.NotFound(message="attempt not found")
    }
    @queries.attempt_steps(client, id).map(row => {
      step_id: row.step_id,
      progress: step_progress(row),
    })
  })
}
