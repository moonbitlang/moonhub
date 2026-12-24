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
    #|SET not_before_ms = excluded.not_before_ms, claim_token=NULL
  // Register before remote I/O. Linking the object and removing its recovery
  // intent happen in one transaction. A killed upload cannot create an orphan.
  ignore(tx.execute(sql, params=[location, key, now + 3600000L]))
}

///|
pub async fn release_blob(
  tx : @database.DbTransaction,
  location : String,
  key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_blob_garbage
    #|WHERE location = $1
    #|  AND key = $2
    #|  AND kind = 'object' AND claim_token IS NULL
  tx.execute(sql, params=[location, key]) == 1
}

///|
pub async fn defer_blob_cleanup(
  tx : @database.DbTransaction,
  location : String,
  key : String,
  kind : String,
  now : Int64,
  token : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_blob_garbage SET not_before_ms=$4, claim_token=NULL
    #|WHERE location=$1 AND key=$2 AND kind=$3 AND claim_token=$5
  ignore(tx.execute(sql, params=[location, key, kind, now + 60000L, token]))
}

///|
pub async fn due_blob_cleanup(
  client : @database.Database,
  now : Int64,
) -> Array[(String, String, String, Int64)] {
  let sql =
    // language = SQL
    #|WITH due AS (
    #| SELECT location,key,kind FROM pipeline_blob_garbage g
    #| WHERE not_before_ms <= $1 AND (kind='object' OR NOT EXISTS
    #|   (SELECT 1 FROM pipeline_artifact a WHERE a.storage_key=g.key))
    #| ORDER BY not_before_ms,location,key,kind LIMIT 100 FOR UPDATE SKIP LOCKED)
    #|UPDATE pipeline_blob_garbage g SET claim_token=nextval('pipeline_cleanup_token'),not_before_ms=$1::bigint+60000
    #|FROM due WHERE (g.location,g.key,g.kind)=(due.location,due.key,due.kind)
    #|RETURNING g.location,g.key,g.kind,g.claim_token
  client
  .query_all(sql, params=[now])
  .map(row => {
    (
      row.get_name("location"),
      row.get_name("key"),
      row.get_name("kind"),
      row.get_name("claim_token"),
    )
  })
}

///|
pub async fn finish_blob_cleanup(
  client : @database.Database,
  location : String,
  key : String,
  kind : String,
  token : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_blob_garbage
    #|WHERE location = $1
    #|  AND key = $2
    #|  AND kind = $3 AND claim_token=$4
  ignore(client.execute(sql, params=[location, key, kind, token]))
}
