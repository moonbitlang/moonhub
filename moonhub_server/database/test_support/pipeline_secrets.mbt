///|
pub async fn stored_secret(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT value
    #|FROM repository_secret
  client.query_one(sql).get_name("value")
}

///|
pub async fn run_definition(
  client : @database.Database,
  run_id : @ids.RunId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT definition_json
    #|FROM pipeline_run
    #|WHERE id = $1
  client.query_one(sql, params=[run_id.0]).get_name("definition_json")
}

///|
pub struct SecretAuditRow {
  detail : String
}

///|
pub async fn secret_audit(client : @database.Database) -> Array[SecretAuditRow] {
  let sql =
    // language = SQL
    #|SELECT detail
    #|FROM repository_audit
    #|WHERE kind LIKE 'secret_%'
  client.query_all(sql).map(row => { detail: row.get_name("detail"), })
}

///|
pub async fn secret_delivery_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_secret_delivery
  client.query_all(sql).length()
}

///|
pub struct LogChunksRow {
  content : String
}

///|
pub async fn log_chunks(client : @database.Database) -> Array[LogChunksRow] {
  let sql =
    // language = SQL
    #|SELECT content
    #|FROM pipeline_log_chunk
  client.query_all(sql).map(row => { content: row.get_name("content"), })
}

///|
pub async fn grant_run_membership(
  client : @database.Database,
  bob_id : @ids.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_collaborator (repository_id, user_id, role)
    #|VALUES (1, $1, 'write')
    #|ON CONFLICT (repository_id, user_id) DO UPDATE SET role = 'write'
  client.execute(sql, params=[bob_id.0])
}
