///|
pub async fn expire_cache(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  now : Int64,
) -> Unit {
  let update_pipeline_cache_sql =
    // language = SQL
    #|UPDATE pipeline_cache
    #|SET state = 'deleted'
    #|WHERE repository_id = $1
    #|  AND artifact_id IN (
    #|    SELECT id
    #|    FROM pipeline_artifact
    #|    WHERE repository_id = $2
    #|      AND (state = 'deleted' OR expires_ms <= $3)
    #|  )
  let update_pipeline_artifact_sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'deleted'
    #|WHERE repository_id = $1
    #|  AND kind = 'cache'
    #|  AND id IN (
    #|    SELECT artifact_id
    #|    FROM pipeline_cache
    #|    WHERE repository_id = $2
    #|      AND state = 'deleted'
    #|  )
  ignore(tx.execute(update_pipeline_cache_sql, params=[repo.0, repo.0, now]))
  ignore(tx.execute(update_pipeline_artifact_sql, params=[repo.0, repo.0]))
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
  let sql =
    // language = SQL
    #|SELECT a.id, a.attempt_id, a.state
    #|FROM pipeline_cache c
    #|JOIN pipeline_artifact a ON a.id = c.artifact_id
    #|WHERE c.repository_id = $1
    #|  AND c.scope = $2
    #|  AND c.key = $3
    #|  AND c.version = $4
    #|  AND c.state <> 'deleted'
  tx
  .query_opt(sql, params=[repo.0, scope, key, version])
  .map(row => {
    id: row.get_name("id"),
    state: row.get_name("state"),
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
  })
}

///|
pub async fn cache_count(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_cache
    #|WHERE repository_id = $1
  tx.query_one(sql, params=[repo.0]).get_name("count")
}

///|
pub async fn active_cache_count(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_cache
    #|WHERE repository_id = $1
    #|  AND state <> 'deleted'
  tx.query_one(sql, params=[repo.0]).get_name("count")
}

///|
pub async fn pending_cache_count(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_cache
    #|WHERE repository_id = $1
    #|  AND state = 'pending'
  tx.query_one(sql, params=[repo.0]).get_name("count")
}

///|
pub async fn oldest_entry(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT artifact_id
    #|FROM pipeline_cache
    #|WHERE repository_id = $1
    #|  AND state = 'ready'
    #|ORDER BY last_access_ms, artifact_id
    #|LIMIT 1
  tx.query_opt(sql, params=[repo.0]).map(row => row.get_name("artifact_id"))
}

///|
pub async fn evict_cache(tx : @database.DbTransaction, id : Int64) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_cache
    #|SET state = 'deleted'
    #|WHERE artifact_id = $1
  ignore(tx.execute(sql, params=[id]))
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
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact (
    #|  repository_id,
    #|  run_id,
    #|  attempt_id,
    #|  name,
    #|  storage_key,
    #|  state,
    #|  kind,
    #|  created_ms,
    #|  expires_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5, 'pending', 'cache', $6, $7)
    #|RETURNING id
  tx
  .query_one(sql, params=[
    repo.0,
    run.0,
    attempt.0,
    name,
    storage_key,
    now,
    now + 3600000L,
  ])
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
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_cache (
    #|  artifact_id,
    #|  repository_id,
    #|  scope,
    #|  key,
    #|  version,
    #|  state,
    #|  created_ms,
    #|  last_access_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5, 'pending', $6, $7)
  ignore(tx.execute(sql, params=[id, repo.0, scope, key, version, now, now]))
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
  let sql =
    // language = SQL
    #|SELECT a.*
    #|FROM pipeline_cache c
    #|JOIN pipeline_artifact a ON a.id = c.artifact_id
    #|WHERE c.repository_id = $1
    #|  AND c.scope = $2
    #|  AND c.key = $3
    #|  AND c.version = $4
    #|  AND c.state <> 'deleted'
    #|  AND a.attempt_id = $5
    #|  AND a.expires_ms > $6
    #|FOR UPDATE
  tx
  .query_opt(sql, params=[repo.0, scope, key, version, attempt.0, now])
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
  let update_pipeline_artifact_sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'ready',
    #|  expires_ms = $1
    #|WHERE id = $2
  let update_pipeline_cache_sql =
    // language = SQL
    #|UPDATE pipeline_cache
    #|SET state = 'ready',
    #|  last_access_ms = $1
    #|WHERE artifact_id = $2
  ignore(
    tx.execute(update_pipeline_artifact_sql, params=[now + 604800000L, id]),
  )
  ignore(tx.execute(update_pipeline_cache_sql, params=[now, id]))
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
  let sql =
    // language = SQL
    #|SELECT a.id, c.key
    #|FROM pipeline_cache c
    #|JOIN pipeline_artifact a ON a.id = c.artifact_id
    #|WHERE c.repository_id = $1
    #|  AND c.scope = $2
    #|  AND c.version = $3
    #|  AND c.state = 'ready'
    #|  AND a.state = 'ready'
    #|  AND a.expires_ms > $4
    #|  AND substr(c.key, 1, length($5)) = $6
    #|ORDER BY CASE WHEN c.key = $7 THEN 0 ELSE 1 END, c.created_ms DESC, a.id DESC
    #|LIMIT 1
  tx
  .query_opt(sql, params=[repo.0, scope, version, now, lookup, lookup, lookup])
  .map(row => { id: row.get_name("id"), key: row.get_name("key"), })
}

///|
pub async fn touch_cache(
  tx : @database.DbTransaction,
  id : Int64,
  now : Int64,
) -> Unit {
  let update_pipeline_cache_sql =
    // language = SQL
    #|UPDATE pipeline_cache
    #|SET last_access_ms = $1
    #|WHERE artifact_id = $2
  let update_pipeline_artifact_sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET expires_ms = $1
    #|WHERE id = $2
  ignore(tx.execute(update_pipeline_cache_sql, params=[now, id]))
  ignore(
    tx.execute(update_pipeline_artifact_sql, params=[now + 604800000L, id]),
  )
}
