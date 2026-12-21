///|
pub async fn request_cancellation(
  client : @database.Database,
  run_id : @ids.RunId,
) -> Int32 {
  client.execute("UPDATE pipeline_run SET cancel_requested=TRUE WHERE id=$1", params=[
    run_id.0,
  ])
}

///|
pub async fn schedule_cancellation(
  client : @database.Database,
  clock_val : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_job_attempt SET cancel_at_ms=$1 WHERE id=$2",
    params=[clock_val, id.0],
  )
}

///|
pub async fn clear_cancellation(
  client : @database.Database,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_job_attempt SET cancel_at_ms=NULL WHERE id=$1",
    params=[id.0],
  )
}

///|
pub async fn revoke_provider(
  client : @database.Database,
  provider_id : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_provider SET revoked=TRUE WHERE id=$1", params=[
    provider_id,
  ])
}

///|
pub async fn exhaust_oidc_requests(
  client : @database.Database,
  clock_val : Int64,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_oidc_runtime SET requests=256,expires_ms=$1 WHERE attempt_id=$2",
    params=[clock_val, id.0],
  )
}

///|
pub async fn reset_oidc_requests(
  client : @database.Database,
  id : @ids.AttemptId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_oidc_runtime SET requests=0 WHERE attempt_id=$1",
    params=[id.0],
  )
}

///|
pub async fn disable_alice_by_name(client : @database.Database) -> Int32 {
  client.execute("UPDATE \"user\" SET status='disabled' WHERE name_key='alice'")
}
