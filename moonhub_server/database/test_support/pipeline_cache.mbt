///|
pub async fn delete_cache_scope(
  client : @database.Database,
  next_id : @ids.RunId,
) -> Int32 {
  client.execute("DELETE FROM pipeline_cache_scope WHERE run_id=$1", params=[
    next_id.0,
  ])
}

///|
pub async fn seed_cache_scope(
  client : @database.Database,
  run_id : @ids.RunId,
  scope : String,
  base_scope : String,
  default_scope : String,
) -> Int32 {
  client.execute("INSERT INTO pipeline_cache_scope VALUES($1,$2,$3,$4)", params=[
    run_id.0,
    scope,
    base_scope,
    default_scope,
  ])
}

///|
pub async fn cache_scope(
  client : @database.Database,
  run_id : @ids.RunId,
) -> String {
  client
  .query_one("SELECT scope FROM pipeline_cache_scope WHERE run_id=$1", params=[
    run_id.0,
  ])
  .get_name("scope")
}

///|
pub async fn artifact_exists(client : @database.Database, old : Int64) -> Bool {
  client.query_opt("SELECT id FROM pipeline_artifact WHERE id=$1", params=[old])
  is Some(_)
}

///|
pub async fn expire_artifact(
  client : @database.Database,
  clock_val : Int64,
  recent : Int64,
) -> Int32 {
  client.execute("UPDATE pipeline_artifact SET expires_ms=$1 WHERE id=$2", params=[
    clock_val, recent,
  ])
}

///|
pub async fn seed_cache_history(
  client : @database.Database,
  clock_val : Int64,
  old : Int64,
) -> Int32 {
  client.execute(
    "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<998) INSERT INTO pipeline_artifact(repository_id,run_id,attempt_id,name,storage_key,state,kind,created_ms,expires_ms) SELECT repository_id,run_id,attempt_id,'filler-' || i,'cache-filler-' || i,'ready','cache',$1,expires_ms FROM pipeline_artifact,n WHERE id=$2",
    params=[clock_val, old],
  )
}

///|
pub async fn seed_cache_entry(
  client : @database.Database,
  clock_val : Int64,
  clock_val_2 : Int64,
  old : Int64,
) -> Int32 {
  client.execute(
    "INSERT INTO pipeline_cache(artifact_id,repository_id,scope,key,version,state,created_ms,last_access_ms) SELECT a.id,a.repository_id,c.scope,a.name,c.version,'ready',$1,$2 FROM pipeline_artifact a,pipeline_cache c WHERE c.artifact_id=$3 AND a.name LIKE 'filler-%'",
    params=[clock_val, clock_val_2, old],
  )
}

///|
pub async fn cache_state(client : @database.Database, old : Int64) -> String {
  client
  .query_one("SELECT state FROM pipeline_cache WHERE artifact_id=$1", params=[
    old,
  ])
  .get_name("state")
}

///|
pub async fn live_cache_count(client : @database.Database) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_cache WHERE state <> 'deleted'",
  )
  .get_name("count")
}

///|
pub async fn mark_caches_pending(client : @database.Database) -> Int32 {
  client.execute(
    "UPDATE pipeline_cache SET state='pending' WHERE artifact_id IN (SELECT artifact_id FROM pipeline_cache WHERE key LIKE 'filler-%' LIMIT 99)",
  )
}

///|
pub async fn deleted_cache_count(client : @database.Database) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_cache WHERE state='deleted'",
  )
  .get_name("count")
}
