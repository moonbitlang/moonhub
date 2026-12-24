///|
pub async fn blob_garbage_total(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM pipeline_blob_garbage
  client.query_one(sql).get_name("n")
}

///|
pub async fn mark_artifact_deleted(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'deleted'
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn delete_run(client : @database.Database, run_id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_run
    #|WHERE id = $1
  client.execute(sql, params=[run_id])
}

///|
pub async fn namespace_pending_cleanup(
  client : @database.Database,
  key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT key
    #|FROM pipeline_blob_garbage
    #|WHERE key = $1
    #|  AND kind = 'namespace'
  client.query_opt(sql, params=[key]) is Some(_)
}

///|
pub async fn set_cleanup_deadline(
  client : @database.Database,
  clock_val : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_blob_garbage
    #|SET not_before_ms = $1
  client.execute(sql, params=[clock_val])
}

///|
pub async fn blob_pending_cleanup(
  client : @database.Database,
  key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT key
    #|FROM pipeline_blob_garbage
    #|WHERE key = $1
  client.query_opt(sql, params=[key]) is Some(_)
}

///|
pub async fn enqueue_blob_cleanup(
  client : @database.Database,
  location : String,
  key : String,
  not_before_ms : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_blob_garbage (location, key, kind, not_before_ms)
    #|VALUES ($1, $2, 'namespace', $3)
  client.execute(sql, params=[location, key, not_before_ms])
}

///|
pub async fn add_artifact_location(
  client : @database.Database,
  id : Int64,
  location : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_location (artifact_id, location)
    #|VALUES ($1, $2)
  client.execute(sql, params=[id, location])
}

///|
pub async fn artifact_location_count(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_artifact
  client.query_one(sql).get_name("n")
}
