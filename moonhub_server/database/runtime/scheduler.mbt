///|
pub async fn has_waiting_job(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job
    #|WHERE run_id = $1
    #|  AND status = 'waiting'
    #|LIMIT 1
  tx.query_opt(sql, params=[run_id.0]) is Some(_)
}

///|
pub async fn waiting_for_admission(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT run_id
    #|FROM pipeline_run_schedule
    #|WHERE run_id = $1
    #|  AND admitted = FALSE
  tx.query_opt(sql, params=[run_id.0]) is Some(_)
}

///|
pub struct WaitingJob {
  id : JobId
  job_key : String
}

///|
pub async fn waiting_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
) -> Array[WaitingJob] {
  let sql =
    // language = SQL
    #|SELECT id, job_key
    #|FROM pipeline_job
    #|WHERE run_id = $1
    #|  AND status = 'waiting'
    #|ORDER BY ordinal
  tx
  .query_all(sql, params=[run_id.0])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    job_key: row.get_name("job_key"),
  })
}

///|
pub async fn still_waiting(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job
    #|WHERE id = $1
    #|  AND status = 'waiting'
  tx.query_opt(sql, params=[job_id.0]) is Some(_)
}

///|
pub async fn dependency_statuses(
  tx : @database.DbTransaction,
  run_id : RunId,
  job_key : String,
) -> Array[JobState] {
  let sql =
    // language = SQL
    #|SELECT j.status, j.conclusion
    #|FROM pipeline_job_need n
    #|JOIN pipeline_job j ON j.run_id = n.run_id
    #|  AND j.job_key = n.needs_job_key
    #|WHERE n.run_id = $1
    #|  AND n.job_key = $2
  tx
  .query_all(sql, params=[run_id.0, job_key])
  .map(row => JobState::parse(row.get_name("status")))
}

///|
pub async fn matrix_expanded(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_matrix_expansion
    #|WHERE job_id = $1
  tx.query_opt(sql, params=[job_id.0]) is Some(_)
}

///|
pub async fn ancestor_conclusions(
  tx : @database.DbTransaction,
  run_id : RunId,
  job_key : String,
  prefix : String,
) -> Array[Conclusion?] {
  let sql =
    // language = SQL
    #|WITH RECURSIVE ancestors(job_key) AS (
    #|  SELECT needs_job_key
    #|  FROM pipeline_job_need
    #|  WHERE run_id = $1
    #|    AND job_key = $2
    #|  UNION
    #|  SELECT n.needs_job_key
    #|  FROM pipeline_job_need n
    #|  JOIN ancestors a ON a.job_key = n.job_key
    #|  WHERE n.run_id = $3
    #|    AND substr(n.needs_job_key, 1, length(n.job_key) + 1) <> n.job_key || '/'
    #|)
    #|SELECT j.conclusion
    #|FROM ancestors a
    #|JOIN pipeline_job j ON j.run_id = $4
    #|  AND j.job_key = a.job_key
    #|WHERE substr(j.job_key, 1, length($5)) = $6
  tx
  .query_all(sql, params=[run_id.0, job_key, run_id.0, run_id.0, prefix, prefix])
  .map(row => decode_conclusion(row.get_name("conclusion")))
}

///|
pub async fn has_slot(tx : @database.DbTransaction, job_id : JobId) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_concurrency_slot
    #|WHERE job_id = $1
  tx.query_opt(sql, params=[job_id.0]) is Some(_)
}

///|
pub async fn waiting_for_slot(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_concurrency_slot
    #|WHERE job_id = $1
    #|  AND admitted = FALSE
  tx.query_opt(sql, params=[job_id.0]) is Some(_)
}

///|
pub async fn scheduling_status(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> JobState {
  let sql =
    // language = SQL
    #|SELECT status
    #|FROM pipeline_job
    #|WHERE id = $1
  let row = tx.query_one(sql, params=[job_id.0])
  JobState::parse(row.get_name("status"))
}

///|
pub async fn set_allow_failure(
  tx : @database.DbTransaction,
  allow_failure : Bool,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET allow_failure = $1
    #|WHERE id = $2
    #|  AND status = 'waiting'
  tx.execute(sql, params=[allow_failure, job_id.0])
}

///|
pub async fn record_scheduling_error(
  tx : @database.DbTransaction,
  message : String,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET scheduling_error = $1
    #|WHERE id = $2
  tx.execute(sql, params=[message, job_id.0])
}

///|
pub async fn resolve_waiting_job(
  tx : @database.DbTransaction,
  job_id : JobId,
  allowed : Bool?,
) -> Int32 {
  let queue_job_sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'queued'
    #|WHERE id = $1
    #|  AND status = 'waiting'
  let skip_job_sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = 'skipped'
    #|WHERE id = $1
    #|  AND status = 'waiting'
  let fail_job_sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = 'failure'
    #|WHERE id = $1
    #|  AND status = 'waiting'
  tx.execute(
    match allowed {
      Some(true) => queue_job_sql
      Some(false) => skip_job_sql
      None => fail_job_sql
    },
    params=[job_id.0],
  )
}

///|
pub struct ReconciliationCursor {
  after_id : Int64
  upper_id : Int64
}

///|
pub async fn reconciliation_cursor(
  tx : @database.DbTransaction,
) -> ReconciliationCursor? {
  let sql =
    // language = SQL
    #|SELECT after_id, upper_id
    #|FROM pipeline_reconciliation
    #|WHERE singleton = 1
    #|FOR UPDATE SKIP LOCKED
  tx
  .query_opt(sql)
  .map(row => {
    after_id: row.get_name("after_id"),
    upper_id: row.get_name("upper_id"),
  })
}

///|
pub async fn last_active_run(tx : @database.DbTransaction) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(MAX(id), 0) AS last_id
    #|FROM pipeline_current_run
    #|WHERE status IN ('queued', 'running')
  let row = tx.query_one(sql)
  row.get_name("last_id")
}

///|
pub async fn active_runs(
  tx : @database.DbTransaction,
  after : Int64,
  upper : Int64,
) -> Array[(RunId, Int64)] {
  let sql =
    // language = SQL
    #|SELECT id, repository_id
    #|FROM pipeline_current_run
    #|WHERE status IN ('queued', 'running')
    #|  AND id > $1
    #|  AND id <= $2
    #|ORDER BY id
    #|LIMIT 100
  tx
  .query_all(sql, params=[after, upper])
  .map(row => (@ids.Id::new(row.get_name("id")), row.get_name("repository_id")))
}

///|
pub async fn advance_cursor(
  tx : @database.DbTransaction,
  after : Int64,
  upper : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_reconciliation
    #|SET after_id = $1,
    #|  upper_id = $2
    #|WHERE singleton = 1
  tx.execute(sql, params=[after, upper])
}

///|
pub async fn release_stale_deployment_slots(
  tx : @database.DbTransaction,
  after : Int64,
  last : Int64,
  repo : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_concurrency_slot
    #|WHERE job_id IN (
    #|  SELECT j.id
    #|  FROM pipeline_job j
    #|  JOIN pipeline_job_deployment d ON d.job_id = j.id
    #|  WHERE j.run_id > $1
    #|    AND j.run_id <= $2 AND j.run_id IN (SELECT id FROM pipeline_run WHERE repository_id=$3)
    #|    AND j.status = 'queued'
    #|    AND NOT EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_deployment_admission a
    #|      WHERE a.job_id = j.id
    #|    )
    #|)
  tx.execute(sql, params=[after, last, repo])
}

///|
pub async fn recheck_queued_deployments(
  tx : @database.DbTransaction,
  after : Int64,
  last : Int64,
  repo : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'waiting'
    #|WHERE run_id > $1
    #|  AND run_id <= $2 AND run_id IN (SELECT id FROM pipeline_run WHERE repository_id=$3)
    #|  AND status = 'queued'
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_job_deployment d
    #|    WHERE d.job_id = pipeline_job.id
    #|  )
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_deployment_admission a
    #|    WHERE a.job_id = pipeline_job.id
    #|  )
  tx.execute(sql, params=[after, last, repo])
}

///|
pub async fn admit_runs(
  tx : @database.DbTransaction,
  after : Int64,
  last : Int64,
  repo : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    $|\{admit_concurrency}
    #|  AND pending.run_id > $1
    #|  AND pending.run_id <= $2 AND pending.repository_id=$3
  tx.execute(sql, params=[after, last, repo])
}

///|
pub struct MatrixGroup {
  run_id : RunId
  matrix_group : String
  matrix_fail_fast : Bool
}

///|
pub async fn matrix_group(
  tx : @database.DbTransaction,
  job_id : JobId,
) -> MatrixGroup {
  let sql =
    // language = SQL
    #|SELECT run_id, matrix_group, matrix_fail_fast
    #|FROM pipeline_job
    #|WHERE id = $1
  let row = tx.query_one(sql, params=[job_id.0])
  {
    run_id: @ids.Id::new(row.get_name("run_id")),
    matrix_group: row.get_name("matrix_group"),
    matrix_fail_fast: row.get_name("matrix_fail_fast"),
  }
}

///|
pub async fn cancel_matrix_waiters(
  tx : @database.DbTransaction,
  run_id : RunId,
  group : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = 'cancelled'
    #|WHERE run_id = $1
    #|  AND matrix_group = $2
    #|  AND status IN ('waiting', 'queued')
  tx.execute(sql, params=[run_id.0, group])
}

///|
pub async fn fence_matrix_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  run_id : RunId,
  group : String,
  job_id : JobId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE status <> 'completed'
    #|  AND job_id IN (
    #|    SELECT id
    #|    FROM pipeline_job
    #|    WHERE run_id = $2
    #|      AND matrix_group = $3
    #|      AND id <> $4
    #|  )
  tx.execute(sql, params=[now, run_id.0, group, job_id.0])
}

///|
/// The scan page is only a hint. A transfer or cancellation can win the gap
/// between cursor commit and scheduling.
pub async fn lock_schedule_scope(
  tx : @database.DbTransaction,
  repo : Int64,
  wait~ : Bool,
) -> Bool {
  let suffix = if wait { "" } else { "SKIP LOCKED" }
  let sql =
    // language = SQL
    #|SELECT id FROM repository WHERE id=$1 AND ready
    $|FOR KEY SHARE \{suffix}
  guard tx.query_opt(sql, params=[repo]) is Some(_) else { return false }
  if wait {
    tx.lock(Schedule(repo))
    true
  } else {
    tx.try_lock(Schedule(repo))
  }
}

///|
pub async fn active_schedule_page(
  tx : @database.DbTransaction,
  repo : Int64,
  after : Int64,
  last : Int64,
) -> Array[RunId] {
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_current_run
    #|WHERE repository_id=$1 AND id > $2 AND id <= $3
    #|  AND status IN ('queued','running')
    #|ORDER BY id FOR UPDATE
  tx
  .query_all(sql, params=[repo, after, last])
  .map(row => @ids.Id::new(row.get_name("id")))
}
