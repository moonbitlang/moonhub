///|
pub async fn artifact_storage_key(
  client : @database.Database,
  id : Int64,
) -> String {
  let sql =
    // language = SQL
    #|SELECT storage_key
    #|FROM pipeline_artifact
    #|WHERE id = $1
  client.query_one(sql, params=[id]).get_name("storage_key")
}

///|
pub async fn artifact_state(client : @database.Database, id : Int64) -> String {
  let sql =
    // language = SQL
    #|SELECT state
    #|FROM pipeline_artifact
    #|WHERE id = $1
  client.query_one(sql, params=[id]).get_name("state")
}

///|
pub async fn artifact_runtime_hash(client : @database.Database) -> String {
  let sql =
    // language = SQL
    #|SELECT token_hash
    #|FROM pipeline_artifact_runtime
  client.query_one(sql).get_name("token_hash")
}

///|
pub async fn set_block_size(
  client : @database.Database,
  size : Int64,
  artifact_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact_block
    #|SET size = $1
    #|WHERE artifact_id = $2
  client.execute(sql, params=[size, artifact_id])
}

///|
pub async fn artifact_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_artifact
  client.query_all(sql).length()
}

///|
pub async fn artifact_runtime_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_artifact_runtime
  client.query_all(sql).length()
}

///|
pub async fn artifact_capability_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_artifact_capability
  client.query_all(sql).length()
}

///|
pub async fn expire_artifact_capability(
  client : @database.Database,
  clock_val : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact_capability
    #|SET expires_ms = $1
  client.execute(sql, params=[clock_val])
}

///|
pub async fn expire_artifact_runtime(
  client : @database.Database,
  expires_ms : Int64,
  token_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact_runtime
    #|SET expires_ms = $1
    #|WHERE token_hash = $2
  client.execute(sql, params=[expires_ms, token_hash])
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
  let sql =
    // language = SQL
    #|SELECT SUM(size)::bigint AS total
    #|FROM pipeline_artifact_block
    #|WHERE artifact_id = $1
  let row = client.query_one(sql, params=[id])
  { total: row.get_name("total"), }
}

///|
pub async fn binary_artifact_id(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_artifact
    #|WHERE name = 'bin-linux'
    #|  AND state = 'ready'
  client.query_one(sql).get_name("id")
}

///|
pub async fn expire_api_capability(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact_api_capability
    #|SET expires_ms = 0
  client.execute(sql)
}

///|
pub async fn expire_download_artifact(
  client : @database.Database,
  artifact_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET expires_ms = 0
    #|WHERE id = $1
  client.execute(sql, params=[artifact_id])
}

///|
pub async fn seed_artifact_grants(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
  execution_id : String,
  expires_ms : Int64,
  count : Int32,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_runtime (token_hash, attempt_id, execution_id, origin, expires_ms)
    #|SELECT 'seed-art-' || ($1::bigint)::text || '-' || i::text, $1, $2, 'https://results.example', $3
    #|FROM generate_series(1, $4) AS i
  ignore(
    client.execute(sql, params=[attempt_id.0, execution_id, expires_ms, count]),
  )
}

///|
pub async fn attempt_artifact_runtime_count(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_artifact_runtime
    #|WHERE attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}

///|
pub async fn seed_artifact_capabilities(
  client : @database.Database,
  runtime_hash : String,
  artifact_id : Int64,
  expires_ms : Int64,
  count : Int32,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_capability (token_hash, runtime_hash, artifact_id, operation, expires_ms)
    #|SELECT 'seed-cap-' || ($2::bigint)::text || '-' || i::text, $1, $2, 'read', $3
    #|FROM generate_series(1, $4) AS i
  ignore(
    client.execute(sql, params=[runtime_hash, artifact_id, expires_ms, count]),
  )
}

///|
pub async fn attempt_artifact_capability_count(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_artifact_capability c
    #|JOIN pipeline_artifact_runtime r ON r.token_hash = c.runtime_hash
    #|WHERE r.attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}

///|
pub async fn seed_api_downloads(
  client : @database.Database,
  api_hash : String,
  artifact_id : Int64,
  expires_ms : Int64,
  count : Int32,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_api_capability (token_hash, api_hash, artifact_id, expires_ms)
    #|SELECT 'seed-dl-' || ($2::bigint)::text || '-' || i::text, $1, $2, $3
    #|FROM generate_series(1, $4) AS i
  ignore(client.execute(sql, params=[api_hash, artifact_id, expires_ms, count]))
}

///|
pub async fn attempt_api_download_count(
  client : @database.Database,
  attempt_id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_artifact_api_capability c
    #|JOIN pipeline_api_runtime g ON g.token_hash = c.api_hash
    #|WHERE g.attempt_id = $1
  client.query_one(sql, params=[attempt_id.0]).get_name("n")
}

///|
pub async fn hold_expired_capabilities(
  tx : @database.DbTransaction,
  now : Int64,
) -> Unit {
  let artifact_sql =
    // language = SQL
    #|SELECT token_hash FROM pipeline_artifact_capability
    #|WHERE expires_ms <= $1 ORDER BY expires_ms, token_hash LIMIT 1 FOR UPDATE
  let api_sql =
    // language = SQL
    #|SELECT token_hash FROM pipeline_artifact_api_capability
    #|WHERE expires_ms <= $1 ORDER BY expires_ms, token_hash LIMIT 1 FOR UPDATE
  ignore(tx.query_one(artifact_sql, params=[now]))
  ignore(tx.query_one(api_sql, params=[now]))
}

///|
pub async fn artifact_block_count(
  client : @database.Database,
  id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n FROM pipeline_artifact_block WHERE artifact_id = $1
  client.query_one(sql, params=[id]).get_name("n")
}

///|
pub async fn hold_artifact_block(
  tx : @database.DbTransaction,
  id : Int64,
  block : String,
) -> Unit {
  let sql =
    // language = SQL
    #|SELECT block_id FROM pipeline_artifact_block
    #|WHERE artifact_id = $1 AND block_id = $2 FOR UPDATE
  ignore(tx.query_one(sql, params=[id, block]))
}
