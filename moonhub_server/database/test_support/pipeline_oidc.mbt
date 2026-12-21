///|
pub async fn request_cancellation(
  client : @database.DbClient,
  run_id : @ids.RunId,
) -> Int32 {
  client.execute("UPDATE pipeline_run SET cancel_requested=1 WHERE id=?", params=[
    run_id,
  ])
}

///|
pub async fn schedule_cancellation(
  client : @database.DbClient,
  clock_val : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute("UPDATE pipeline_job_attempt SET cancel_at_ms=? WHERE id=?", params=[
    clock_val, id,
  ])
}

///|
pub async fn clear_cancellation(
  client : @database.DbClient,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_job_attempt SET cancel_at_ms=NULL WHERE id=?",
    params=[id],
  )
}

///|
pub async fn revoke_provider(
  client : @database.DbClient,
  provider_id : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_provider SET revoked=1 WHERE id=?", params=[
    provider_id,
  ])
}

///|
pub async fn exhaust_oidc_requests(
  client : @database.DbClient,
  clock_val : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_oidc_runtime SET requests=256,expires_ms=? WHERE attempt_id=?",
    params=[clock_val, id],
  )
}

///|
pub async fn reset_oidc_requests(
  client : @database.DbClient,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_oidc_runtime SET requests=0 WHERE attempt_id=?",
    params=[id],
  )
}

///|
pub async fn disable_alice_by_name(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE \"user\" SET status='disabled' WHERE name_key='alice'")
}
