///|
pub async fn provider_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_provider
  client.query_all(sql).length()
}

///|
pub async fn attempt_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job_attempt
  client.query_all(sql).length()
}

///|
pub struct AttemptTokenHashRow {
  token_hash : String
}

///|
pub async fn attempt_token_hash(
  client : @database.Database,
) -> AttemptTokenHashRow {
  let sql =
    // language = SQL
    #|SELECT token_hash
    #|FROM pipeline_job_attempt
  let row = client.query_one(sql)
  { token_hash: row.get_name("token_hash"), }
}

///|
pub async fn provider_token_hash(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT token_hash
    #|FROM pipeline_provider
  client.query_one(sql).get_name("token_hash")
}

///|
pub async fn other_provider_id(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_provider
    #|WHERE name = 'other'
  client.query_one(sql).get_name("id")
}

///|
pub async fn attempted_job_id(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT job_id
    #|FROM pipeline_job_attempt
  client.query_one(sql).get_name("job_id")
}

///|
pub async fn reported_conclusion(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT reported_conclusion
    #|FROM pipeline_job_attempt
  client.query_one(sql).get_name("reported_conclusion")
}

///|
pub async fn seed_secret_delivery(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
  step_id : String,
  env_name : String,
  value : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_secret_delivery (attempt_id, step_id, env_name, value)
    #|VALUES ($1, $2, $3, $4)
  client.execute(sql, params=[attempt_id.0, step_id, env_name, value])
}

///|
pub async fn job_output_total(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_job_output
  client.query_one(sql).get_name("count")
}

///|
pub async fn output_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_job_output
  client.query_all(sql).length()
}

///|
pub struct CancellationTimeRow {
  cancel_at_ms : Int64?
}

///|
pub async fn cancellation_time(
  client : @database.Database,
  id : @ids.AttemptId,
) -> CancellationTimeRow {
  let sql =
    // language = SQL
    #|SELECT cancel_at_ms
    #|FROM pipeline_job_attempt
    #|WHERE id = $1
  let row = client.query_one(sql, params=[id.0])
  { cancel_at_ms: row.get_name("cancel_at_ms"), }
}

///|
pub async fn seed_dependency_repository(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES (2, 'dependency', 'private')
  client.execute(sql)
}

///|
pub async fn dependency_version(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT version
    #|FROM pipeline_dependency_grant
    #|WHERE kind = 'github'
    #|  AND target = 'private/action'
  client.query_one(sql).get_name("version")
}

///|
pub async fn dependency_credential(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT credential
    #|FROM pipeline_dependency_grant
    #|WHERE kind = 'github'
    #|  AND target = 'private/action'
  client.query_one(sql).get_name("credential")
}

///|
pub async fn hold_provider_and_cursor(
  tx : @database.DbTransaction,
  provider : Int64,
) -> Unit {
  let provider_sql =
    // language = SQL
    #|SELECT id FROM pipeline_provider WHERE id=$1 FOR UPDATE
  let cursor_sql =
    // language = SQL
    #|SELECT singleton FROM pipeline_reconciliation WHERE singleton=1 FOR UPDATE
  ignore(tx.query_one(provider_sql, params=[provider]))
  ignore(tx.query_one(cursor_sql))
}
