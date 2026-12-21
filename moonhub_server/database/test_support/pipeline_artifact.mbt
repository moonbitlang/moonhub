///|
pub async fn artifact_storage_key(
  client : @database.Database,
  id : Int64,
) -> String {
  client
  .query_one("SELECT storage_key FROM pipeline_artifact WHERE id=$1", params=[
    id,
  ])
  .get_name("storage_key")
}

///|
pub async fn artifact_state(client : @database.Database, id : Int64) -> String {
  client
  .query_one("SELECT state FROM pipeline_artifact WHERE id=$1", params=[id])
  .get_name("state")
}

///|
pub async fn artifact_runtime_hash(client : @database.Database) -> String {
  client
  .query_one("SELECT token_hash FROM pipeline_artifact_runtime")
  .get_name("token_hash")
}

///|
pub async fn set_block_size(
  client : @database.Database,
  size : Int64,
  artifact_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_artifact_block SET size=$1 WHERE artifact_id=$2",
    params=[size, artifact_id],
  )
}

///|
pub async fn artifact_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM pipeline_artifact").length()
}

///|
pub async fn artifact_runtime_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM pipeline_artifact_runtime").length()
}

///|
pub async fn artifact_capability_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM pipeline_artifact_capability").length()
}

///|
pub async fn expire_artifact_capability(
  client : @database.Database,
  clock_val : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_artifact_capability SET expires_ms=$1", params=[
    clock_val,
  ])
}

///|
pub async fn expire_artifact_runtime(
  client : @database.Database,
  expires_ms : Int64,
  token_hash : String,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_artifact_runtime SET expires_ms=$1 WHERE token_hash=$2",
    params=[expires_ms, token_hash],
  )
}

///|
pub struct ArtifactTotalSizeRow {
  total : Int64
}

///|
pub async fn artifact_total_size(
  client : @database.Database,
  id : Int64,
) -> ArtifactTotalSizeRow {
  let row = client.query_one(
    "SELECT SUM(size)::bigint AS total FROM pipeline_artifact_block WHERE artifact_id=$1",
    params=[id],
  )
  { total: row.get_name("total"), }
}

///|
pub async fn binary_artifact_id(client : @database.Database) -> Int64 {
  client
  .query_one(
    "SELECT id FROM pipeline_artifact WHERE name='bin-linux' AND state='ready'",
  )
  .get_name("id")
}

///|
pub async fn expire_api_capability(client : @database.Database) -> Int32 {
  client.execute("UPDATE pipeline_artifact_api_capability SET expires_ms=0")
}

///|
pub async fn expire_download_artifact(
  client : @database.Database,
  artifact_id : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_artifact SET expires_ms=0 WHERE id=$1", params=[
    artifact_id,
  ])
}
