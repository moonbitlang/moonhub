///|
pub async fn cancel_run_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_current_run SET cancel_requested = TRUE,updated_at=to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') WHERE id = $1 AND status <> 'completed'",
      params=[run_id.0],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_call_expansion SET cancel_requested=TRUE WHERE job_id IN (SELECT id FROM pipeline_job WHERE run_id=$1 AND status<>'completed')",
      params=[run_id.0],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_job SET status = 'completed', conclusion = 'cancelled' WHERE run_id = $1 AND status IN ('queued', 'waiting') AND NOT EXISTS (SELECT 1 FROM pipeline_call_expansion e WHERE e.job_id=pipeline_job.id)",
      params=[run_id.0],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_job_attempt SET cancel_at_ms = COALESCE(cancel_at_ms, $1) WHERE status <> 'completed' AND job_id IN (SELECT id FROM pipeline_job WHERE run_id = $2)",
      params=[now, run_id.0],
    ),
  )
}
