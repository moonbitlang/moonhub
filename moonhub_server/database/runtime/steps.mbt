///|
pub async fn cancel_steps(
  tx : @database.DbTransaction,
  state : String,
  now : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_step
    #|SET
    #|  state = CASE WHEN state = 'running' THEN $1 ELSE 'skipped' END,
    #|  exit_code = CASE WHEN state = 'running' THEN -1 ELSE exit_code END,
    #|  finished_at_ms = COALESCE(finished_at_ms, $2)
    #|WHERE attempt_id = $3
    #|  AND state IN ('running', 'pending')
  tx.execute(sql, params=[state, now, id.0])
}

///|
pub struct StepRecord {
  state : String
  exit_code : Int64
  ordinal : Int64
  step_id : String
}

///|
fn decode_step_record(row : @pgclient.Row) -> StepRecord raise {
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
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_step
    #|WHERE attempt_id = $1
    #|  AND step_id = $2
    #|FOR UPDATE
  tx.query_opt(sql, params=[id.0, step_id]).map(decode_step_record)
}

///|
pub async fn earlier_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  ordinal : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT step_id
    #|FROM pipeline_step
    #|WHERE attempt_id = $1
    #|  AND ordinal < $2
    #|  AND state NOT IN ('success', 'failure', 'skipped')
    #|LIMIT 1
  tx.query_opt(sql, params=[id.0, ordinal]).map(_ => ())
}

///|
pub async fn running_step(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  ordinal : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT step_id
    #|FROM pipeline_step
    #|WHERE attempt_id = $1
    #|  AND ordinal < $2
    #|  AND state IN ('failure', 'timed_out', 'cancelled', 'lost')
    #|LIMIT 1
  tx.query_opt(sql, params=[id.0, ordinal]).map(_ => ())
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
  let sql =
    // language = SQL
    #|UPDATE pipeline_step
    #|SET
    #|  state = $1,
    #|  exit_code = $2,
    #|  started_at_ms = CASE
    #|    WHEN $3 = 'running' THEN COALESCE(started_at_ms, $4)
    #|    ELSE started_at_ms
    #|  END,
    #|  finished_at_ms = CASE
    #|    WHEN $5 <> 'running' THEN COALESCE(finished_at_ms, $6)
    #|    ELSE finished_at_ms
    #|  END
    #|WHERE attempt_id = $7
    #|  AND step_id = $8
  tx.execute(sql, params=[
    state,
    exit_code,
    state,
    started,
    state,
    finished,
    id.0,
    step_id,
  ])
}

///|
pub async fn attempt_steps(
  client : @database.Database,
  id : @ids.AttemptId,
) -> Array[StepRecord] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_step
    #|WHERE attempt_id = $1
    #|ORDER BY ordinal
  client.query_all(sql, params=[id.0]).map(decode_step_record)
}
