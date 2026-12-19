///|
pub async fn expire_cache(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_cache SET state='deleted' WHERE repository_id=? AND artifact_id IN (SELECT id FROM pipeline_artifact WHERE repository_id=? AND (state='deleted' OR expires_ms<=?))",
      params=[repo, repo, now],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_artifact SET state='deleted' WHERE repository_id=? AND kind='cache' AND id IN (SELECT artifact_id FROM pipeline_cache WHERE repository_id=? AND state='deleted')",
      params=[repo, repo],
    ),
  )
}

///|
pub struct Reservation {
  id : Int64
  state : String
  attempt_id : @ids.AttemptId
}

///|
pub async fn cache_reservation(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  scope : String,
  key : String,
  version : String,
) -> Reservation? {
  tx
  .query_opt(
    "SELECT a.id,a.attempt_id,a.state FROM pipeline_cache c JOIN pipeline_artifact a ON a.id=c.artifact_id WHERE c.repository_id=? AND c.scope=? AND c.key=? AND c.version=? AND c.state <> 'deleted'",
    params=[repo, scope, key, version],
  )
  .map(row => {
    id: row.get_name("id"),
    state: row.get_name("state"),
    attempt_id: row.get_name("attempt_id"),
  })
}

///|
pub async fn cache_count(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64 {
  tx
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_cache WHERE repository_id=?",
    params=[repo],
  )
  .get_name("count")
}

///|
pub async fn active_cache_count(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64 {
  tx
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_cache WHERE repository_id=? AND state <> 'deleted'",
    params=[repo],
  )
  .get_name("count")
}

///|
pub async fn pending_cache_count(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64 {
  tx
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_cache WHERE repository_id=? AND state='pending'",
    params=[repo],
  )
  .get_name("count")
}

///|
pub async fn oldest_entry(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64? {
  tx
  .query_opt(
    "SELECT artifact_id FROM pipeline_cache WHERE repository_id=? AND state='ready' ORDER BY last_access_ms,artifact_id LIMIT 1",
    params=[repo],
  )
  .map(row => row.get_name("artifact_id"))
}

///|
pub async fn evict_cache(tx : @database.DbTransaction, id : Int64) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_cache SET state='deleted' WHERE artifact_id=?",
      params=[id],
    ),
  )
  delete_artifact(tx, id)
}

///|
pub async fn insert_cache_artifact(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  run : @ids.RunId,
  attempt : @ids.AttemptId,
  name : String,
  storage_key : String,
  now : Int64,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO pipeline_artifact(repository_id,run_id,attempt_id,name,storage_key,state,kind,created_ms,expires_ms) VALUES(?,?,?,?,?,'pending','cache',?,?) RETURNING id",
    params=[repo, run, attempt, name, storage_key, now, now + 3600000L],
  )
  .get_name("id")
}

///|
pub async fn reserve_cache(
  tx : @database.DbTransaction,
  id : Int64,
  repo : @domain.RepositoryId,
  scope : String,
  key : String,
  version : String,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO pipeline_cache(artifact_id,repository_id,scope,key,version,state,created_ms,last_access_ms) VALUES(?,?,?,?,?,'pending',?,?)",
      params=[id, repo, scope, key, version, now, now],
    ),
  )
}

///|
pub struct CacheUpload {
  state : String
  id : Int64
  size : Int64
}

///|
pub async fn find_cache_upload(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  scope : String,
  key : String,
  version : String,
  attempt : @ids.AttemptId,
  now : Int64,
) -> CacheUpload? {
  tx
  .query_opt(
    "SELECT a.* FROM pipeline_cache c JOIN pipeline_artifact a ON a.id=c.artifact_id WHERE c.repository_id=? AND c.scope=? AND c.key=? AND c.version=? AND c.state <> 'deleted' AND a.attempt_id=? AND a.expires_ms>?",
    params=[repo, scope, key, version, attempt, now],
  )
  .map(row => {
    state: row.get_name("state"),
    id: row.get_name("id"),
    size: row.get_name("size"),
  })
}

///|
pub async fn finalize_cache(
  tx : @database.DbTransaction,
  id : Int64,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_artifact SET state='ready',expires_ms=? WHERE id=?",
      params=[now + 604800000L, id],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE pipeline_cache SET state='ready',last_access_ms=? WHERE artifact_id=?",
      params=[now, id],
    ),
  )
}

///|
pub struct CacheHit {
  id : Int64
  key : String
}

///|
pub async fn lookup_cache(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  scope : String,
  version : String,
  now : Int64,
  lookup : String,
) -> CacheHit? {
  tx
  .query_opt(
    "SELECT a.id,c.key FROM pipeline_cache c JOIN pipeline_artifact a ON a.id=c.artifact_id WHERE c.repository_id=? AND c.scope=? AND c.version=? AND c.state='ready' AND a.state='ready' AND a.expires_ms>? AND substr(c.key,1,length(?))=? ORDER BY CASE WHEN c.key=? THEN 0 ELSE 1 END,c.created_ms DESC,a.id DESC LIMIT 1",
    params=[repo, scope, version, now, lookup, lookup, lookup],
  )
  .map(row => { id: row.get_name("id"), key: row.get_name("key"), })
}

///|
pub async fn touch_cache(
  tx : @database.DbTransaction,
  id : Int64,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_cache SET last_access_ms=? WHERE artifact_id=?",
      params=[now, id],
    ),
  )
  ignore(
    tx.execute("UPDATE pipeline_artifact SET expires_ms=? WHERE id=?", params=[
      now + 604800000L,
      id,
    ]),
  )
}
