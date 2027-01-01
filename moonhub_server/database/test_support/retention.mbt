///|
pub struct RetentionAttemptLogState {
  log_bytes : Int64
  logs_expired_at : String?
  chunk_count : Int64
  tail_count : Int64
}

///|
pub struct RetentionRunSummary {
  status : String
  conclusion : String?
  source_ref : String
}

///|
pub async fn seed_retention_completed_run(
  client : @database.Database,
  number : Int64,
  sha : String,
  source_ref : String,
  updated_at : String,
  log_text~ : String = "",
) -> (Int64, Int64) {
  let run_sql =
    // language = SQL
    #|INSERT INTO pipeline_run (
    #|  repository_id, number, requested_by_user_id, workflow_path, workflow_name,
    #|  source_branch, commit_sha, source_ref, definition_version, workflow_source,
    #|  definition_json, status, conclusion, created_at, updated_at, finished_at_ms
    #|)
    #|VALUES (
    #|  1, $1, 1, 'build.yml', 'Build',
    #|  'master', $2, $3, 10, 'workflow',
    #|  '{"run_name":"","name":"Build","jobs":[]}', 'completed', 'success', $4, $4, 1700000000000
    #|)
    #|RETURNING id
  let run_id : Int64 = client
    .query_one(run_sql, params=[number, sha, source_ref, updated_at])
    .get_name("id")
  let job_sql =
    // language = SQL
    #|INSERT INTO pipeline_job (run_id, job_key, ordinal, status, conclusion)
    #|VALUES ($1, 'build', 0, 'completed', 'success')
    #|RETURNING id
  let job_id : Int64 = client.query_one(job_sql, params=[run_id]).get_name("id")
  let log_bytes = log_text.length().to_int64()
  let attempt_sql =
    // language = SQL
    #|INSERT INTO pipeline_job_attempt (
    #|  job_id, number, status, conclusion, created_at, finished_at, log_sequence, log_bytes
    #|)
    #|VALUES ($1, 1, 'completed', 'success', $2, $2, $3, $4)
    #|RETURNING id
  let seq = if log_bytes > 0L { 1L } else { 0L }
  let attempt_id : Int64 = client
    .query_one(attempt_sql, params=[job_id, updated_at, seq, log_bytes])
    .get_name("id")
  if log_bytes > 0L {
    let chunk_sql =
      // language = SQL
      #|INSERT INTO pipeline_log_chunk (attempt_id, sequence, step_id, stream, content, payload_hash)
      #|VALUES ($1, 1, 'build', 'stdout', $2, 'hash-1')
    ignore(client.execute(chunk_sql, params=[attempt_id, log_text]))
    let tail_sql =
      // language = SQL
      #|INSERT INTO pipeline_log_tail (attempt_id, step_id, stream, content)
      #|VALUES ($1, 'build', 'stdout', 'tail')
    ignore(client.execute(tail_sql, params=[attempt_id]))
  }
  (run_id, attempt_id)
}

///|
pub async fn seed_retention_active_run(
  client : @database.Database,
  number : Int64,
  sha : String,
  source_ref : String,
  updated_at : String,
) -> Int64 {
  let run_sql =
    // language = SQL
    #|INSERT INTO pipeline_run (
    #|  repository_id, number, requested_by_user_id, workflow_path, workflow_name,
    #|  source_branch, commit_sha, source_ref, definition_version, workflow_source,
    #|  definition_json, status, created_at, updated_at
    #|)
    #|VALUES (
    #|  1, $1, 1, 'build.yml', 'Build',
    #|  'master', $2, $3, 10, 'workflow',
    #|  '{"run_name":"","name":"Build","jobs":[]}', 'running', $4, $4
    #|)
    #|RETURNING id
  client
  .query_one(run_sql, params=[number, sha, source_ref, updated_at])
  .get_name("id")
}

///|
pub async fn seed_retention_merge_check_run(
  client : @database.Database,
  mr_number : Int64,
  run_number : Int64,
  sha : String,
  source_ref : String,
  updated_at : String,
  open~ : Bool = true,
) -> Int64 {
  let mr_status = if open { "open" } else { "closed" }
  let mr_sql =
    // language = SQL
    #|INSERT INTO merge_request (
    #|  repository_id, number, author_id, title, source_branch, target_branch,
    #|  status, range_activity_id, head_sha, target_sha, merge_base_sha, test_merge_sha
    #|)
    #|VALUES (1, $1, 1, 'Retention PR', 'feature', 'master', $2, 1, $3, $3, $3, $3)
    #|RETURNING id
  let mr_id : Int64 = client
    .query_one(mr_sql, params=[mr_number, mr_status, sha])
    .get_name("id")
  let mc_sql =
    // language = SQL
    #|INSERT INTO merge_check (merge_request_id, range_activity_id, generation, workflow_path, state, conclusion)
    #|VALUES ($1, 1, 1, 'build.yml', 'completed', 'success')
    #|RETURNING id
  let mc_id : Int64 = client.query_one(mc_sql, params=[mr_id]).get_name("id")
  let run_sql =
    // language = SQL
    #|INSERT INTO pipeline_run (
    #|  repository_id, number, requested_by_user_id, workflow_path, workflow_name,
    #|  source_branch, commit_sha, source_ref, definition_version, workflow_source,
    #|  definition_json, status, conclusion, created_at, updated_at, finished_at_ms, merge_check_id
    #|)
    #|VALUES (
    #|  1, $1, 1, 'build.yml', 'Build',
    #|  'feature', $2, $3, 10, 'workflow',
    #|  '{"run_name":"","name":"Build","jobs":[]}', 'completed', 'success', $4, $4, 1700000000000, $5
    #|)
    #|RETURNING id
  client
  .query_one(run_sql, params=[run_number, sha, source_ref, updated_at, mc_id])
  .get_name("id")
}

///|
pub async fn seed_retention_reused_consumer(
  client : @database.Database,
  source_run_id : Int64,
  consumer_number : Int64,
  sha : String,
  source_ref : String,
  updated_at : String,
) -> Int64 {
  let source_job_id : Int64 = client
    .query_one("SELECT id FROM pipeline_job WHERE run_id = $1 LIMIT 1", params=[
      source_run_id,
    ])
    .get_name("id")
  let consumer_run_id = seed_retention_active_run(
    client, consumer_number, sha, source_ref, updated_at,
  )
  let consumer_job_id : Int64 = client
    .query_one(
      "INSERT INTO pipeline_job (run_id, job_key, ordinal, status) VALUES ($1, 'build', 0, 'queued') RETURNING id",
      params=[consumer_run_id],
    )
    .get_name("id")
  ignore(
    client.execute(
      "INSERT INTO pipeline_job_reuse (job_id, source_job_id) VALUES ($1, $2)",
      params=[consumer_job_id, source_job_id],
    ),
  )
  consumer_run_id
}

///|
pub async fn seed_retention_ref_event(
  client : @database.Database,
  source_key : String,
  reference : String,
  sha : String,
  state : String,
  created_at : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_ref_event (
    #|  repository_id, actor_id, source_key, reference, old_sha, new_sha, pin_ref, state, created_at
    #|)
    #|VALUES (1, 1, $1, $2, $3, $3, '', $4, $5)
    #|RETURNING id
  let id : Int64 = client
    .query_one(sql, params=[source_key, reference, sha, state, created_at])
    .get_name("id")
  ignore(
    client.execute(
      "UPDATE repository_ref_event SET pin_ref = $1 WHERE id = $2",
      params=["refs/moonhub/push-events/" + id.to_string(), id],
    ),
  )
  id
}

///|
pub async fn retention_attempt_log_state(
  client : @database.Database,
  attempt_id : Int64,
) -> RetentionAttemptLogState {
  let sql =
    // language = SQL
    #|SELECT
    #|  a.log_bytes,
    #|  a.logs_expired_at,
    #|  (SELECT COUNT(*) FROM pipeline_log_chunk WHERE attempt_id = a.id) AS chunk_count,
    #|  (SELECT COUNT(*) FROM pipeline_log_tail WHERE attempt_id = a.id) AS tail_count
    #|FROM pipeline_job_attempt a
    #|WHERE a.id = $1
  let row = client.query_one(sql, params=[attempt_id])
  {
    log_bytes: row.get_name("log_bytes"),
    logs_expired_at: row.get_name("logs_expired_at"),
    chunk_count: row.get_name("chunk_count"),
    tail_count: row.get_name("tail_count"),
  }
}

///|
pub async fn retention_run_summary(
  client : @database.Database,
  run_id : Int64,
) -> RetentionRunSummary {
  let row = client.query_one(
    "SELECT status, conclusion, source_ref FROM pipeline_run WHERE id = $1",
    params=[run_id],
  )
  {
    status: row.get_name("status"),
    conclusion: row.get_name("conclusion"),
    source_ref: row.get_name("source_ref"),
  }
}

///|
pub async fn make_ref_garbage_due_now(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
) -> Int32 {
  client.execute(
    "UPDATE repository_ref_garbage SET next_attempt_at = '2000-01-01 00:00:00' WHERE repository_id = $1",
    params=[repository_id.0],
  )
}
