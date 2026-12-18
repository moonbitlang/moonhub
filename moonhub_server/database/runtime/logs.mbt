///|
pub struct LogTail {
  step_id : String
  stream : String
  content : String
}

///|
fn decode_log_tail(row : @database.DbRow) -> LogTail raise {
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
  tx
  .query_all(
    "SELECT step_id, stream, content FROM pipeline_log_tail WHERE attempt_id = ? ORDER BY step_id, stream",
    params=[attempt_id],
  )
  .map(decode_log_tail)
}

///|
pub async fn flush_tail(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
  step : String,
  stream : String,
  mask : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_log_chunk (attempt_id, step_id, stream, content, payload_hash) VALUES (?, ?, ?, ?, '')",
    params=[attempt_id, step, stream, mask],
  )
}

///|
pub async fn clear_tails(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  tx.execute("DELETE FROM pipeline_log_tail WHERE attempt_id = ?", params=[
    attempt_id,
  ])
}

///|
pub async fn clear_oidc(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  tx.execute("DELETE FROM pipeline_oidc_runtime WHERE attempt_id=?", params=[
    attempt_id,
  ])
}

///|
pub async fn clear_deliveries(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Int32 {
  tx.execute("DELETE FROM pipeline_secret_delivery WHERE attempt_id = ?", params=[
    attempt_id,
  ])
}

///|
pub struct ChunkHash {
  payload_hash : String
}

///|
fn decode_chunk_hash(row : @database.DbRow) -> ChunkHash raise {
  { payload_hash: row.get_name("payload_hash"), }
}

///|
pub async fn existing_chunk(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  wire_sequence : Int64,
) -> ChunkHash? {
  tx
  .query_opt(
    "SELECT payload_hash FROM pipeline_log_chunk WHERE attempt_id = ? AND sequence = ?",
    params=[id, wire_sequence],
  )
  .map(decode_chunk_hash)
}

///|
pub struct TailContent {
  content : String
}

///|
fn decode_tail_content(row : @database.DbRow) -> TailContent raise {
  { content: row.get_name("content"), }
}

///|
pub async fn log_tail(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
  stream : String,
) -> TailContent? {
  tx
  .query_opt(
    "SELECT content FROM pipeline_log_tail WHERE attempt_id = ? AND step_id = ? AND stream = ?",
    params=[id, step_id, stream],
  )
  .map(decode_tail_content)
}

///|
pub async fn log_secrets(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Array[SecretValue] {
  tx
  .query_all(
    "SELECT DISTINCT value FROM pipeline_secret_delivery WHERE attempt_id = ?",
    params=[id],
  )
  .map(decode_secret_value)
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
  tx.execute(
    "INSERT INTO pipeline_log_chunk (attempt_id, sequence, step_id, stream, content, payload_hash) VALUES (?, ?, ?, ?, ?, ?)",
    params=[id, wire_sequence, step_id, stream, content, hash],
  )
}

///|
pub async fn save_tail(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  step_id : String,
  stream : String,
  tail : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_log_tail (attempt_id, step_id, stream, content) VALUES (?, ?, ?, ?) ON CONFLICT (attempt_id, step_id, stream) DO UPDATE SET content = excluded.content",
    params=[id, step_id, stream, tail],
  )
}

///|
pub async fn advance_log(
  tx : @database.DbTransaction,
  wire_sequence : Int64,
  size : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_job_attempt SET log_sequence = ?, log_bytes = log_bytes + ? WHERE id = ?",
    params=[wire_sequence, size, id],
  )
}

///|
pub struct LogAttempt {
  status : String
}

///|
fn decode_log_attempt(row : @database.DbRow) -> LogAttempt raise {
  { status: row.get_name("status"), }
}

///|
pub async fn log_attempt(
  tx : @database.DbReadSnapshot,
  attempt_id : @ids.AttemptId,
  id : @ids.RunId,
) -> LogAttempt? {
  tx
  .query_opt(
    "SELECT a.status FROM pipeline_job_attempt a JOIN pipeline_job j ON j.id = a.job_id WHERE a.id = ? AND j.run_id = ?",
    params=[attempt_id, id],
  )
  .map(decode_log_attempt)
}

///|
pub struct LogChunk {
  id : Int64
  step_id : String
  stream : String
  content : String
}

///|
fn decode_log_chunk(row : @database.DbRow) -> LogChunk raise {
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
  tx
  .query_all(
    "SELECT id, step_id, stream, content FROM pipeline_log_chunk WHERE attempt_id = ? AND id > ? ORDER BY id LIMIT 101",
    params=[attempt_id, after],
  )
  .map(decode_log_chunk)
}
