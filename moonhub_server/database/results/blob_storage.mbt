///|
pub async fn capture_storage_location(
  tx : @database.DbTransaction,
  id : Int64,
  location : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_location (artifact_id, location)
    #|VALUES ($1, $2)
  ignore(tx.execute(sql, params=[id, location]))
}

///|
pub async fn reserve_blob(
  tx : @database.DbTransaction,
  location : String,
  key : String,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_blob_garbage (location, key, kind, not_before_ms)
    #|VALUES ($1, $2, 'object', $3)
    #|ON CONFLICT (location, key, kind) DO UPDATE
    #|SET not_before_ms = excluded.not_before_ms
  // Register before remote I/O. Linking the object and removing its recovery
  // intent happen in one transaction. A killed upload cannot create an orphan.
  ignore(tx.execute(sql, params=[location, key, now + 3600000L]))
}

///|
pub async fn release_blob(
  tx : @database.DbTransaction,
  location : String,
  key : String,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_blob_garbage
    #|WHERE location = $1
    #|  AND key = $2
    #|  AND kind = 'object'
  ignore(tx.execute(sql, params=[location, key]))
}

///|
pub async fn defer_blob_cleanup(
  tx : @database.DbTransaction,
  location : String,
  key : String,
  kind : String,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_blob_garbage (location, key, kind, not_before_ms)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (location, key, kind) DO UPDATE
    #|SET
    #|  not_before_ms = GREATEST(pipeline_blob_garbage.not_before_ms, excluded.not_before_ms)
  // Move failed work behind untried work in later batches. Preserve any longer
  // upload/cascade grace period already recorded by a concurrent operation.
  ignore(tx.execute(sql, params=[location, key, kind, now + 60000L]))
}

///|
pub async fn due_blob_cleanup(
  client : @database.Database,
  now : Int64,
) -> Array[(String, String, String)] {
  let sql =
    // language = SQL
    #|SELECT location, key, kind
    #|FROM pipeline_blob_garbage
    #|WHERE not_before_ms <= $1
    #|ORDER BY not_before_ms
    #|LIMIT 100
  client
  .query_all(sql, params=[now])
  .map(row => {
    (row.get_name("location"), row.get_name("key"), row.get_name("kind"))
  })
}

///|
pub async fn finish_blob_cleanup(
  client : @database.Database,
  location : String,
  key : String,
  kind : String,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_blob_garbage
    #|WHERE location = $1
    #|  AND key = $2
    #|  AND kind = $3
  ignore(client.execute(sql, params=[location, key, kind]))
}
