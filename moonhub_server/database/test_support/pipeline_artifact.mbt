///|
pub async fn artifact_storage_key(
  client : @database.DbClient,
  id : Int64,
) -> String {
  client
  .query_one("SELECT storage_key FROM pipeline_artifact WHERE id=?", params=[id])
  .get_name("storage_key")
}

///|
pub async fn artifact_state(client : @database.DbClient, id : Int64) -> String {
  client
  .query_one("SELECT state FROM pipeline_artifact WHERE id=?", params=[id])
  .get_name("state")
}

///|
pub async fn artifact_runtime_hash(client : @database.DbClient) -> String {
  client
  .query_one("SELECT token_hash FROM pipeline_artifact_runtime")
  .get_name("token_hash")
}

///|
pub async fn set_block_size(
  client : @database.DbClient,
  size : Int64,
  artifact_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_artifact_block SET size=? WHERE artifact_id=?",
    params=[size, artifact_id],
  )
}

///|
pub async fn artifact_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_artifact").length()
}

///|
pub async fn artifact_runtime_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_artifact_runtime").length()
}

///|
pub async fn artifact_capability_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_artifact_capability").length()
}

///|
pub async fn expire_artifact_capability(
  client : @database.DbClient,
  clock_val : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_artifact_capability SET expires_ms=?", params=[
    clock_val,
  ])
}

///|
pub async fn expire_artifact_runtime(
  client : @database.DbClient,
  expires_ms : Int64,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_artifact_runtime SET expires_ms=? WHERE token_hash=?",
    params=[expires_ms, token_hash],
  )
}

///|
pub struct ArtifactTotalSizeRow {
  total : Int64
}

///|
pub async fn artifact_total_size(
  client : @database.DbClient,
  id : Int64,
) -> ArtifactTotalSizeRow {
  let row = client.query_one(
    "SELECT SUM(size) AS total FROM pipeline_artifact_block WHERE artifact_id=?",
    params=[id],
  )
  { total: row.get_name("total"), }
}

///|
pub async fn binary_artifact_id(client : @database.DbClient) -> Int64 {
  client
  .query_one(
    "SELECT id FROM pipeline_artifact WHERE name='bin-linux' AND state='ready'",
  )
  .get_name("id")
}

///|
pub async fn expire_api_capability(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE pipeline_artifact_api_capability SET expires_ms=0")
}

///|
pub async fn expire_download_artifact(
  client : @database.DbClient,
  artifact_id : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_artifact SET expires_ms=0 WHERE id=?", params=[
    artifact_id,
  ])
}
