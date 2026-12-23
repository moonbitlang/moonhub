///|
pub async fn cancel_run_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
  now : Int64,
) -> Unit {
  let scope =
    // language = SQL
    #|SELECT repository_id FROM pipeline_run WHERE id=$1
  let update_pipeline_current_run_sql =
    // language = SQL
    #|UPDATE pipeline_current_run
    #|SET
    #|  cancel_requested = TRUE,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND status <> 'completed'
  let update_pipeline_call_expansion_sql =
    // language = SQL
    #|UPDATE pipeline_call_expansion
    #|SET cancel_requested = TRUE
    #|WHERE job_id IN (
    #|  SELECT id
    #|  FROM pipeline_job
    #|  WHERE run_id = $1
    #|    AND status <> 'completed'
    #|)
  let update_pipeline_job_sql =
    // language = SQL
    #|UPDATE pipeline_job
    #|SET status = 'completed',
    #|  conclusion = 'cancelled'
    #|WHERE run_id = $1
    #|  AND status IN ('queued', 'waiting')
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_call_expansion e
    #|    WHERE e.job_id = pipeline_job.id
    #|  )
  let update_pipeline_job_attempt_sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE status <> 'completed'
    #|  AND job_id IN (
    #|    SELECT id
    #|    FROM pipeline_job
    #|    WHERE run_id = $2
    #|  )
  if tx.query_opt(scope, params=[run_id.0]) is Some(row) {
    tx.lock(Schedule(row.get_name("repository_id")))
  }
  ignore(tx.execute(update_pipeline_current_run_sql, params=[run_id.0]))
  ignore(tx.execute(update_pipeline_call_expansion_sql, params=[run_id.0]))
  ignore(tx.execute(update_pipeline_job_sql, params=[run_id.0]))
  ignore(tx.execute(update_pipeline_job_attempt_sql, params=[now, run_id.0]))
}
