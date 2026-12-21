///|
pub async fn blob_garbage_total(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT COUNT(*) AS n FROM pipeline_blob_garbage")
  .get_name("n")
}

///|
pub async fn mark_artifact_deleted(
  client : @database.DbClient,
  id : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_artifact SET state='deleted' WHERE id=?", params=[
    id,
  ])
}

///|
pub async fn delete_run(client : @database.DbClient, run_id : Int64) -> Int32 {
  client.execute("DELETE FROM pipeline_run WHERE id=?", params=[run_id])
}

///|
pub async fn namespace_pending_cleanup(
  client : @database.DbClient,
  key : String,
) -> Bool {
  client.query_opt(
    "SELECT key FROM pipeline_blob_garbage WHERE key=? AND kind='namespace'",
    params=[key],
  )
  is Some(_)
}

///|
pub async fn set_cleanup_deadline(
  client : @database.DbClient,
  clock_val : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_blob_garbage SET not_before_ms=?", params=[
    clock_val,
  ])
}

///|
pub async fn blob_pending_cleanup(
  client : @database.DbClient,
  key : String,
) -> Bool {
  client.query_opt("SELECT key FROM pipeline_blob_garbage WHERE key=?", params=[
    key,
  ])
  is Some(_)
}

///|
pub async fn enqueue_bad_blob(
  client : @database.DbClient,
  location : String,
  not_before_ms : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms) VALUES(?,'location','namespace',?)",
    params=[location, not_before_ms],
  )
}

///|
pub async fn enqueue_good_blob(
  client : @database.DbClient,
  good : String,
  clock_val : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms) VALUES(?,'good','namespace',?)",
    params=[good, clock_val],
  )
}

///|
pub async fn enqueue_unreachable_blob(
  client : @database.DbClient,
  location : String,
  key : String,
  not_before_ms : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms) VALUES(?,?,'namespace',?)",
    params=[location, key, not_before_ms],
  )
}

///|
pub async fn enqueue_healthy_blob(
  client : @database.DbClient,
  good : String,
  clock_val : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms) VALUES(?,'healthy','namespace',?)",
    params=[good, clock_val],
  )
}

///|
pub async fn add_artifact_location(
  client : @database.DbClient,
  id : Int64,
  location : String,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_artifact_location(artifact_id,location) VALUES(?,?)",
    params=[id, location],
  )
}

///|
pub async fn artifact_location_count(client : @database.DbClient) -> Int64 {
  client.query_one("SELECT count(*) AS n FROM pipeline_artifact").get_name("n")
}
