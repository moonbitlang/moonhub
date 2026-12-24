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

///|
pub async fn seed_oidc_grants(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
  execution_id : String,
  expires_ms : Int64,
  count : Int32,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_oidc_runtime (token_hash, attempt_id, execution_id, expires_ms)
    #|SELECT 'seed-oidc-' || ($1::bigint)::text || '-' || ($3::bigint)::text || '-' || i::text, $1, $2, $3
    #|FROM generate_series(1, $4) AS i
  ignore(
    client.execute(sql, params=[attempt_id.0, execution_id, expires_ms, count]),
  )
}

///|
pub async fn oidc_grant_count(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_oidc_runtime
    #|WHERE attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}

///|
pub async fn set_oidc_requests(
  client : @database.Database,
  token_hash : String,
  count : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_oidc_runtime
    #|SET requests = $2
    #|WHERE token_hash = $1
  client.execute(sql, params=[token_hash, count])
}

///|
pub async fn oidc_request_sum(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(requests)::bigint, 0) AS n
    #|FROM pipeline_oidc_runtime
    #|WHERE attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}

///|
pub async fn hold_secret_delivery(tx : @database.DbTransaction) -> Unit {
  let sql =
    // language = SQL
    #|LOCK TABLE pipeline_secret_delivery IN SHARE MODE
  ignore(tx.execute(sql))
}

///|
pub async fn attempt_is_locked(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id FROM pipeline_job_attempt WHERE id = $1 FOR UPDATE SKIP LOCKED
  tx.query_opt(sql, params=[id.0]) is None
}

///|
pub async fn expire_oidc_grant(
  client : @database.Database,
  hash : String,
  now : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_oidc_runtime SET expires_ms = $2 WHERE token_hash = $1
  client.execute(sql, params=[hash, now])
}
