///|
pub async fn cancel_steps(
  tx : @database.DbTransaction,
  state : String,
  now : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_step SET state = CASE WHEN state='running' THEN ? ELSE 'skipped' END, exit_code = CASE WHEN state='running' THEN -1 ELSE exit_code END, finished_at_ms = COALESCE(finished_at_ms, ?) WHERE attempt_id = ? AND state IN ('running','pending')",
    params=[state, now, id],
  )
}

///|
pub struct StepRecord {
  state : String
  exit_code : Int64
  ordinal : Int64
  step_id : String
}

///|
fn decode_step_record(row : @database.DbRow) -> StepRecord raise {
  {
    state: row.get_name("state"),
    exit_code: row.get_name("exit_code"),
    ordinal: row.get_name("ordinal"),
    step_id: row.get_name("step_id"),
  }
}

///|
pub async fn current_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
) -> StepRecord? {
  tx
  .query_opt(
    "SELECT * FROM pipeline_step WHERE attempt_id = ? AND step_id = ? FOR UPDATE",
    params=[id, step_id],
  )
  .map(decode_step_record)
}

///|
pub async fn earlier_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  ordinal : Int64,
) -> Unit? {
  tx
  .query_opt(
    "SELECT step_id FROM pipeline_step WHERE attempt_id = ? AND ordinal < ? AND state NOT IN ('success', 'failure', 'skipped') LIMIT 1",
    params=[id, ordinal],
  )
  .map(_ => ())
}

///|
pub async fn running_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  ordinal : Int64,
) -> Unit? {
  tx
  .query_opt(
    "SELECT step_id FROM pipeline_step WHERE attempt_id = ? AND ordinal < ? AND state IN ('failure', 'timed_out', 'cancelled', 'lost') LIMIT 1",
    params=[id, ordinal],
  )
  .map(_ => ())
}

///|
pub async fn update_step(
  tx : @database.DbTransaction,
  state : String,
  exit_code : Int64,
  started : Int64,
  finished : Int64,
  id : @ids.AttemptId,
  step_id : String,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_step SET state = ?, exit_code = ?, started_at_ms = CASE WHEN ? = 'running' THEN COALESCE(started_at_ms, ?) ELSE started_at_ms END, finished_at_ms = CASE WHEN ? <> 'running' THEN COALESCE(finished_at_ms, ?) ELSE finished_at_ms END WHERE attempt_id = ? AND step_id = ?",
    params=[state, exit_code, state, started, state, finished, id, step_id],
  )
}

///|
pub async fn attempt_steps(
  client : @database.DbClient,
  id : @ids.AttemptId,
) -> Array[StepRecord] {
  client
  .query_all(
    "SELECT * FROM pipeline_step WHERE attempt_id = ? ORDER BY ordinal",
    params=[id],
  )
  .map(decode_step_record)
}
