///|
pub async fn cancel_provider_jobs(
  tx : @database.DbTransaction,
  now : Int64,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE provider_id = $2
    #|  AND status <> 'completed'
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider p
    #|    WHERE p.id = pipeline_job_attempt.provider_id
    #|      AND p.repository_scope = 'selected'
    #|  )
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_repository g
    #|    JOIN pipeline_job j ON j.id = pipeline_job_attempt.job_id
    #|    JOIN pipeline_current_run r ON r.id = j.run_id
    #|    WHERE g.provider_id = pipeline_job_attempt.provider_id
    #|      AND g.repository_id = r.repository_id
    #|  )
  tx.execute(sql, params=[now, provider_id])
}

///|
pub async fn change_scope(
  tx : @database.DbTransaction,
  scope : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET repository_scope = $1
    #|WHERE id = $2
    #|  AND revoked = FALSE
  tx.execute(sql, params=[scope, id])
}
