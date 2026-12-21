///|
pub async fn stored_secret(client : @database.Database) -> String {
  client.query_one("SELECT value FROM repository_secret").get_name("value")
}

///|
pub async fn run_definition(
  client : @database.Database,
  run_id : @ids.RunId,
) -> String {
  client
  .query_one("SELECT definition_json FROM pipeline_run WHERE id = $1", params=[
    run_id.0,
  ])
  .get_name("definition_json")
}

///|
pub struct SecretAuditRow {
  detail : String
}

///|
pub async fn secret_audit(client : @database.Database) -> Array[SecretAuditRow] {
  client
  .query_all("SELECT detail FROM repository_audit WHERE kind LIKE 'secret_%'")
  .map(row => { detail: row.get_name("detail"), })
}

///|
pub async fn secret_delivery_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM pipeline_secret_delivery").length()
}

///|
pub struct LogChunksRow {
  content : String
}

///|
pub async fn log_chunks(client : @database.Database) -> Array[LogChunksRow] {
  client
  .query_all("SELECT content FROM pipeline_log_chunk")
  .map(row => { content: row.get_name("content"), })
}

///|
pub async fn grant_run_membership(
  client : @database.Database,
  bob_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO team_member(team_id, user_id, role) SELECT team_id, $1, 'member' FROM repository WHERE id = 1",
    params=[bob_id.0],
  )
}
