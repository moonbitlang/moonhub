///|
pub async fn provider_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM pipeline_provider").length()
}

///|
pub async fn attempt_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT id FROM pipeline_job_attempt").length()
}

///|
pub struct AttemptTokenHashRow {
  token_hash : String
}

///|
pub async fn attempt_token_hash(
  client : @database.DbClient,
) -> AttemptTokenHashRow {
  let row = client.query_one("SELECT token_hash FROM pipeline_job_attempt")
  { token_hash: row.get_name("token_hash"), }
}

///|
pub async fn provider_token_hash(client : @database.DbClient) -> String {
  client
  .query_one("SELECT token_hash FROM pipeline_provider")
  .get_name("token_hash")
}

///|
pub async fn other_provider_id(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT id FROM pipeline_provider WHERE name = 'other'")
  .get_name("id")
}

///|
pub async fn attempted_job_id(client : @database.DbClient) -> Int64 {
  client.query_one("SELECT job_id FROM pipeline_job_attempt").get_name("job_id")
}

///|
pub async fn reported_conclusion(client : @database.DbClient) -> String {
  client
  .query_one("SELECT reported_conclusion FROM pipeline_job_attempt")
  .get_name("reported_conclusion")
}

///|
pub async fn seed_secret_delivery(
  client : @database.DbClient,
  attempt_id : @ids.AttemptId,
  step_id : String,
  env_name : String,
  value : String,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?)",
    params=[attempt_id, step_id, env_name, value],
  )
}

///|
pub async fn job_output_total(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT COUNT(*) AS count FROM pipeline_job_output")
  .get_name("count")
}

///|
pub async fn output_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_job_output").length()
}

///|
pub struct CancellationTimeRow {
  cancel_at_ms : Int64?
}

///|
pub async fn cancellation_time(
  client : @database.DbClient,
  id : @ids.AttemptId,
) -> CancellationTimeRow {
  let row = client.query_one(
    "SELECT cancel_at_ms FROM pipeline_job_attempt WHERE id=?",
    params=[id],
  )
  { cancel_at_ms: row.get_name("cancel_at_ms"), }
}

///|
pub async fn seed_dependency_repository(client : @database.DbClient) -> Int32 {
  client.execute(
    "INSERT INTO repository(team_id,name,visibility) VALUES(2,'dependency','private')",
  )
}

///|
pub async fn dependency_version(client : @database.DbClient) -> Int64 {
  client
  .query_one(
    "SELECT version FROM pipeline_dependency_grant WHERE kind='github' AND target='private/action'",
  )
  .get_name("version")
}

///|
pub async fn dependency_credential(client : @database.DbClient) -> String {
  client
  .query_one(
    "SELECT credential FROM pipeline_dependency_grant WHERE kind='github' AND target='private/action'",
  )
  .get_name("credential")
}
