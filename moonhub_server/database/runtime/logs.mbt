///|
pub struct LogTail {
  step_id : String
  stream : String
  content : String
}

///|
fn decode_log_tail(row : @pgclient.Row) -> LogTail raise {
  {
    step_id: row.get_name("step_id"),
    stream: row.get_name("stream"),
    content: row.get_name("content"),
  }
}

///|
pub async fn log_tails(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Array[LogTail] {
  let sql =
    // language = SQL
    #|SELECT step_id, stream, content
    #|FROM pipeline_log_tail
    #|WHERE attempt_id = $1
    #|ORDER BY step_id, stream
  tx.query_all(sql, params=[attempt_id.0]).map(decode_log_tail)
}

///|
pub async fn flush_tail(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
  step : String,
  stream : String,
  mask : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_log_chunk (attempt_id, step_id, stream, content, payload_hash)
    #|VALUES ($1, $2, $3, $4, '')
  tx.execute(sql, params=[attempt_id.0, step, stream, mask])
}

///|
pub async fn clear_tails(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_log_tail
    #|WHERE attempt_id = $1
  tx.execute(sql, params=[attempt_id.0])
}

///|
pub async fn clear_oidc(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_oidc_runtime
    #|WHERE attempt_id = $1
  tx.execute(sql, params=[attempt_id.0])
}

///|
pub async fn clear_deliveries(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_secret_delivery
    #|WHERE attempt_id = $1
  tx.execute(sql, params=[attempt_id.0])
}

///|
pub struct ChunkHash {
  payload_hash : String
}

///|
fn decode_chunk_hash(row : @pgclient.Row) -> ChunkHash raise {
  { payload_hash: row.get_name("payload_hash"), }
}

///|
pub async fn existing_chunk(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  wire_sequence : Int64,
) -> ChunkHash? {
  let sql =
    // language = SQL
    #|SELECT payload_hash
    #|FROM pipeline_log_chunk
    #|WHERE attempt_id = $1
    #|  AND sequence = $2
  tx.query_opt(sql, params=[id.0, wire_sequence]).map(decode_chunk_hash)
}

///|
pub struct TailContent {
  content : String
}

///|
fn decode_tail_content(row : @pgclient.Row) -> TailContent raise {
  { content: row.get_name("content"), }
}

///|
pub async fn log_tail(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
  stream : String,
) -> TailContent? {
  let sql =
    // language = SQL
    #|SELECT content
    #|FROM pipeline_log_tail
    #|WHERE attempt_id = $1
    #|  AND step_id = $2
    #|  AND stream = $3
  tx.query_opt(sql, params=[id.0, step_id, stream]).map(decode_tail_content)
}

///|
pub async fn log_secrets(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Array[SecretValue] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT value
    #|FROM pipeline_secret_delivery
    #|WHERE attempt_id = $1
  tx.query_all(sql, params=[id.0]).map(decode_secret_value)
}

///|
pub async fn append_log(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  wire_sequence : Int64,
  step_id : String,
  stream : String,
  content : String,
  hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_log_chunk (attempt_id, sequence, step_id, stream, content, payload_hash)
    #|VALUES ($1, $2, $3, $4, $5, $6)
  tx.execute(sql, params=[id.0, wire_sequence, step_id, stream, content, hash])
}

///|
pub async fn save_tail(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
  stream : String,
  tail : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_log_tail (attempt_id, step_id, stream, content)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (attempt_id, step_id, stream) DO UPDATE
    #|SET content = excluded.content
  tx.execute(sql, params=[id.0, step_id, stream, tail])
}

///|
pub async fn advance_log(
  tx : @database.DbTransaction,
  wire_sequence : Int64,
  size : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET log_sequence = $1,
    #|  log_bytes = log_bytes + $2
    #|WHERE id = $3
  tx.execute(sql, params=[wire_sequence, size, id.0])
}

///|
pub struct LogAttempt {
  status : String
  logs_expired_at : String?
}

///|
fn decode_log_attempt(row : @pgclient.Row) -> LogAttempt raise {
  {
    status: row.get_name("status"),
    logs_expired_at: row.get_name("logs_expired_at"),
  }
}

///|
pub async fn log_attempt(
  tx : @database.DbReadSnapshot,
  attempt_id : @ids.AttemptId,
  id : @ids.RunId,
) -> LogAttempt? {
  let sql =
    // language = SQL
    #|SELECT a.status, a.logs_expired_at
    #|FROM pipeline_job_attempt a
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|WHERE a.id = $1
    #|  AND j.run_id = $2
  tx.query_opt(sql, params=[attempt_id.0, id.0]).map(decode_log_attempt)
}

///|
pub struct LogChunk {
  id : Int64
  step_id : String
  stream : String
  content : String
}

///|
fn decode_log_chunk(row : @pgclient.Row) -> LogChunk raise {
  {
    id: row.get_name("id"),
    step_id: row.get_name("step_id"),
    stream: row.get_name("stream"),
    content: row.get_name("content"),
  }
}

///|
pub async fn log_chunks(
  tx : @database.DbReadSnapshot,
  attempt_id : @ids.AttemptId,
  after : Int64,
) -> Array[LogChunk] {
  let sql =
    // language = SQL
    #|SELECT id, step_id, stream, content
    #|FROM pipeline_log_chunk
    #|WHERE attempt_id = $1
    #|  AND id > $2
    #|ORDER BY id
    #|LIMIT 101
  tx.query_all(sql, params=[attempt_id.0, after]).map(decode_log_chunk)
}

///|
pub struct DiagnosticAttempt {
  status : String
  execution_id : String?
  worker_id : Int64?
  lease_until_ms : Int64?
  deadline_ms : Int64?
  cancel_at_ms : Int64?
}

///|
pub async fn diagnostic_attempt(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> DiagnosticAttempt? {
  let sql =
    // language = SQL
    #|SELECT a.status, a.execution_id, a.worker_id, a.lease_until_ms, a.deadline_ms, a.cancel_at_ms
    #|FROM pipeline_job_attempt a
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|JOIN pipeline_current_run r ON r.id = j.run_id
    #|WHERE a.id = $1 FOR UPDATE OF a
  tx
  .query_opt(sql, params=[id.0])
  .map(row => {
    status: row.get_name("status"),
    execution_id: row.get_name("execution_id"),
    worker_id: row.get_name("worker_id"),
    lease_until_ms: row.get_name("lease_until_ms"),
    deadline_ms: row.get_name("deadline_ms"),
    cancel_at_ms: row.get_name("cancel_at_ms"),
  })
}

///|
pub async fn active_step_id(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT step_id FROM pipeline_step WHERE attempt_id=$1 AND state='running'
    #|ORDER BY ordinal DESC LIMIT 1
  tx
  .query_opt(sql, params=[id.0])
  .map(row => row.get_name("step_id"))
  .unwrap_or("")
}

///|
pub async fn diagnostic_usage(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  key : String,
) -> (Bool, Int64, Int64) {
  let sql =
    // language = SQL
    #|SELECT COALESCE(bool_or(payload_hash=$2),false) AS seen, count(*) AS events,
    #| COALESCE(sum(octet_length(content)),0) AS bytes
    #|FROM pipeline_log_chunk WHERE attempt_id=$1 AND sequence IS NULL AND payload_hash LIKE 'diag:%'
  let row = tx.query_all(sql, params=[id.0, key])[0]
  (row.get_name("seen"), row.get_name("events"), row.get_name("bytes"))
}

///|
pub async fn append_diagnostic(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step : String,
  content : String,
  key : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_log_chunk (attempt_id, step_id, stream, content, payload_hash)
    #|VALUES ($1,$2,'stderr',$3,$4)
  ignore(tx.execute(sql, params=[id.0, step, content, key]))
}
