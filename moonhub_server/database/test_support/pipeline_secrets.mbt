///|
pub async fn stored_secret(client : @database.DbClient) -> String {
  client.query_one("SELECT value FROM repository_secret").get_name("value")
}

///|
pub async fn run_definition(
  client : @database.DbClient,
  run_id : @ids.RunId,
) -> String {
  client
  .query_one("SELECT definition_json FROM pipeline_run WHERE id = ?", params=[
    run_id,
  ])
  .get_name("definition_json")
}

///|
pub struct SecretAuditRow {
  detail : String
}

///|
pub async fn secret_audit(client : @database.DbClient) -> Array[SecretAuditRow] {
  client
  .query_all("SELECT detail FROM repository_audit WHERE kind LIKE 'secret_%'")
  .map(row => { detail: row.get_name("detail"), })
}

///|
pub async fn secret_delivery_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_secret_delivery").length()
}

///|
pub struct LogChunksRow {
  content : String
}

///|
pub async fn log_chunks(client : @database.DbClient) -> Array[LogChunksRow] {
  client
  .query_all("SELECT content FROM pipeline_log_chunk")
  .map(row => { content: row.get_name("content"), })
}

///|
pub async fn grant_run_membership(
  client : @database.DbClient,
  bob_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO team_member(team_id, user_id, role) SELECT team_id, ?, 'member' FROM repository WHERE id = 1",
    params=[bob_id],
  )
}
