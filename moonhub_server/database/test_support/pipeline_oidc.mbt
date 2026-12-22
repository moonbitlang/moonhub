///|
pub async fn request_cancellation(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET cancel_requested = TRUE
    #|WHERE id = $1
  client.execute(sql, params=[run_id.0])
}

///|
pub async fn schedule_cancellation(
  client : @database.Database,
  clock_val : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = $1
    #|WHERE id = $2
  client.execute(sql, params=[clock_val, id.0])
}

///|
pub async fn clear_cancellation(
  client : @database.Database,
  id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = NULL
    #|WHERE id = $1
  client.execute(sql, params=[id.0])
}

///|
pub async fn revoke_provider(
  client : @database.Database,
  provider_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET revoked = TRUE
    #|WHERE id = $1
  client.execute(sql, params=[provider_id])
}

///|
pub async fn exhaust_oidc_requests(
  client : @database.Database,
  clock_val : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_oidc_runtime
    #|SET requests = 256,
    #|  expires_ms = $1
    #|WHERE attempt_id = $2
  client.execute(sql, params=[clock_val, id.0])
}

///|
pub async fn reset_oidc_requests(
  client : @database.Database,
  id : @ids.AttemptId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_oidc_runtime
    #|SET requests = 0
    #|WHERE attempt_id = $1
  client.execute(sql, params=[id.0])
}

///|
pub async fn disable_alice_by_name(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET status = 'disabled'
    #|WHERE name_key = 'alice'
  client.execute(sql)
}
