///|
pub async fn block_usage(
  tx : @database.DbTransaction,
  cache : Bool,
  scope : Int64,
  id : Int64,
) -> (Int64, Int64, Int64) {
  let cache_filter =
    // language = SQL
    #|a.kind = 'cache' AND a.repository_id = $2
  let artifact_filter =
    // language = SQL
    #|a.kind = 'artifact' AND a.run_id = $2
  let filter = if cache { cache_filter } else { artifact_filter }
  let sql =
    // language = SQL
    #|SELECT
    #|  COALESCE(SUM(b.size)::bigint, 0) AS total,
    #|  COALESCE(SUM(b.size) FILTER (WHERE b.artifact_id = $1)::bigint, 0) AS own,
    #|  COUNT(*) FILTER (WHERE b.artifact_id = $1) AS count
    #|FROM pipeline_artifact_block b
    #|JOIN pipeline_artifact a ON a.id = b.artifact_id
    $|WHERE \{filter}
  let usage = tx.query_one(sql, params=[id, scope])
  (usage.get_name("total"), usage.get_name("own"), usage.get_name("count"))
}

///|
pub async fn stage_block(
  tx : @database.DbTransaction,
  id : Int64,
  block : String,
  file : String,
  size : Int64,
  digest : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_block (artifact_id, block_id, file_key, size, digest)
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT (artifact_id, block_id) DO UPDATE
    #|SET file_key = excluded.file_key,
    #|  size = excluded.size,
    #|  digest = excluded.digest
  ignore(tx.execute(sql, params=[id, block, file, size, digest]))
}

///|
pub struct Block {
  file_key : String
  size : Int64
  digest : String
}

///|
pub async fn staged_blocks(
  tx : @database.DbTransaction,
  id : Int64,
) -> Map[String, Block] {
  let sql =
    // language = SQL
    #|SELECT block_id, file_key, size, digest
    #|FROM pipeline_artifact_block
    #|WHERE artifact_id = $1
  let staged : Map[String, Block] = Map([])
  for entry in tx.query_all(sql, params=[id]) {
    staged[entry.get_name("block_id")] = {
      file_key: entry.get_name("file_key"),
      size: entry.get_name("size"),
      digest: entry.get_name("digest"),
    }
  }
  staged
}

///|
pub async fn begin_assembly(
  tx : @database.DbTransaction,
  generation : String,
  order : String,
  id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'assembling',
    #|  generation = $1,
    #|  block_order = $2
    #|WHERE id = $3
    #|  AND state = 'pending'
  ignore(tx.execute(sql, params=[generation, order, id]))
}

///|
pub async fn reset_assembly(
  client : @database.Database,
  id : Int64,
  generation : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'pending'
    #|WHERE id = $1
    #|  AND state = 'assembling'
    #|  AND generation = $2
  ignore(client.execute(sql, params=[id, generation]))
}

///|
pub async fn finish_assembly(
  tx : @database.DbTransaction,
  total : Int64,
  digest : String,
  id : Int64,
  generation : String,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'uploaded',
    #|  size = $1,
    #|  digest = $2
    #|WHERE id = $3
    #|  AND generation = $4
    #|  AND state = 'assembling'
  tx.execute(sql, params=[total, digest, id, generation]) == 1
}

///|
pub struct ExpiredArtifact {
  token : Int64
  id : Int64
  storage_key : String
  location : String
}

///|
pub async fn expire_artifacts(
  client : @database.Database,
  now : Int64,
) -> Array[ExpiredArtifact] {
  let update_pipeline_artifact_sql =
    // language = SQL
    #|UPDATE pipeline_artifact
    #|SET state = 'deleted'
    #|WHERE expires_ms <= $1
    #|  OR (
    #|    state IN ('pending', 'assembling', 'uploaded')
    #|    AND created_ms < $2
    #|    AND EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_job_attempt a
    #|      WHERE a.id = attempt_id
    #|        AND a.status = 'completed'
    #|    )
    #|  )
  let update_pipeline_cache_sql =
    // language = SQL
    #|UPDATE pipeline_cache
    #|SET state = 'deleted'
    #|WHERE artifact_id IN (
    #|  SELECT id
    #|  FROM pipeline_artifact
    #|  WHERE state = 'deleted'
    #|)
  let select_pipeline_artifact_sql =
    // language = SQL
    #|WITH due AS (
    #|SELECT a.id, a.storage_key, COALESCE(l.location, 'legacy-fs') AS location
    #|FROM pipeline_artifact a
    #|LEFT JOIN pipeline_artifact_location l ON l.artifact_id = a.id
    #|LEFT JOIN pipeline_blob_garbage g ON g.location = COALESCE(l.location, 'legacy-fs')
    #|  AND g.key = a.storage_key
    #|  AND g.kind = 'namespace'
    #|WHERE a.state = 'deleted'
    #|  AND (g.not_before_ms IS NULL OR g.not_before_ms <= $1)
    #|ORDER BY COALESCE(g.not_before_ms, 0), a.id
    #|LIMIT 100 FOR UPDATE OF a SKIP LOCKED), claimed AS (
    #|INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms,claim_token)
    #|SELECT location,storage_key,'namespace',$1::bigint+60000,nextval('pipeline_cleanup_token') FROM due
    #|ON CONFLICT(location,key,kind) DO UPDATE SET not_before_ms=excluded.not_before_ms,
    #| claim_token=excluded.claim_token WHERE pipeline_blob_garbage.not_before_ms <= $1
    #|RETURNING key,location,claim_token)
    #|SELECT d.*,c.claim_token FROM due d JOIN claimed c ON c.key=d.storage_key AND c.location=d.location
  ignore(
    client.execute(update_pipeline_artifact_sql, params=[now, now - 3600000L]),
  )
  ignore(client.execute(update_pipeline_cache_sql))
  client
  .query_all(select_pipeline_artifact_sql, params=[now])
  .map(row => {
    token: row.get_name("claim_token"),
    id: row.get_name("id"),
    storage_key: row.get_name("storage_key"),
    location: row.get_name("location"),
  })
}

///|
pub async fn finish_namespace_cleanup(
  tx : @database.DbTransaction,
  id : Int64,
  location : String,
  key : String,
  token : Int64,
) -> Unit {
  let current =
    // language = SQL
    #|SELECT a.id FROM pipeline_artifact a JOIN pipeline_blob_garbage g ON g.key=a.storage_key
    #|WHERE a.id=$1 AND a.state='deleted' AND g.kind='namespace' AND g.location=$2 AND g.claim_token=$3
    #|FOR UPDATE OF a,g
  let delete_pipeline_artifact_sql =
    // language = SQL
    #|DELETE FROM pipeline_artifact
    #|WHERE id = $1
    #|  AND state = 'deleted'
  let delete_pipeline_blob_garbage_sql =
    // language = SQL
    #|DELETE FROM pipeline_blob_garbage
    #|WHERE location = $1
    #|  AND key = $2
    #|  AND kind = 'namespace'
  guard tx.query_opt(current, params=[id, location, token]) is Some(_) else {
    return
  }
  ignore(tx.execute(delete_pipeline_artifact_sql, params=[id]))
  ignore(tx.execute(delete_pipeline_blob_garbage_sql, params=[location, key]))
}

///|
pub async fn expire_capabilities(
  client : @database.Database,
  now : Int64,
) -> Unit {
  let artifact_sql =
    // language = SQL
    #|WITH expired AS (
    #|  SELECT token_hash FROM pipeline_artifact_capability
    #|  WHERE expires_ms <= $1
    #|  ORDER BY expires_ms, token_hash
    #|  LIMIT 4096 FOR UPDATE SKIP LOCKED
    #|)
    #|DELETE FROM pipeline_artifact_capability c
    #|USING expired e WHERE c.token_hash = e.token_hash
  let api_sql =
    // language = SQL
    #|WITH expired AS (
    #|  SELECT token_hash FROM pipeline_artifact_api_capability
    #|  WHERE expires_ms <= $1
    #|  ORDER BY expires_ms, token_hash
    #|  LIMIT 4096 FOR UPDATE SKIP LOCKED
    #|)
    #|DELETE FROM pipeline_artifact_api_capability c
    #|USING expired e WHERE c.token_hash = e.token_hash
  ignore(client.execute(artifact_sql, params=[now]))
  ignore(client.execute(api_sql, params=[now]))
}

///|
pub async fn expire_runtime(client : @database.Database, now : Int64) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_artifact_runtime
    #|WHERE expires_ms <= $1
  ignore(client.execute(sql, params=[now]))
}

///|
pub async fn namespace_in_use(
  client : @database.Database,
  key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_artifact
    #|WHERE storage_key = $1
    #|UNION
    #|SELECT 1
    #|FROM pipeline_blob_garbage
    #|WHERE key = $2
    #|  AND kind = 'namespace'
  client.query_opt(sql, params=[key, key]) is Some(_)
}

///|
pub struct StoredArtifact {
  storage_location : String
  storage_key : String
  generation : String
  size : Int64
  digest : String
}

///|
pub async fn user_artifact(
  client : @database.Database,
  id : Int64,
  run_id : @ids.RunId,
  repo : @domain.RepositoryId,
  now : Int64,
) -> StoredArtifact? {
  let sql =
    // language = SQL
    #|SELECT a.*, COALESCE(l.location, 'legacy-fs') AS storage_location
    #|FROM pipeline_artifact a
    #|JOIN pipeline_current_run r ON r.id = a.run_id
    #|LEFT JOIN pipeline_artifact_location l ON l.artifact_id = a.id
    #|WHERE a.id = $1
    #|  AND a.run_id = $2
    #|  AND a.repository_id = $3
    #|  AND a.kind = 'artifact'
    #|  AND a.state = 'ready'
    #|  AND a.expires_ms > $4
  let row = client.query_opt(sql, params=[id, run_id.0, repo.0, now])
  guard row is Some(row) else { return None }
  Some({
    storage_location: row.get_name("storage_location"),
    storage_key: row.get_name("storage_key"),
    generation: row.get_name("generation"),
    size: row.get_name("size"),
    digest: row.get_name("digest"),
  })
}

///|
pub async fn lock_upload(tx : @database.DbTransaction, id : Int64) -> Unit {
  let scope =
    // language = SQL
    #|SELECT a.kind, a.repository_id, a.run_id
    #|FROM pipeline_artifact a
    #|JOIN pipeline_job_attempt attempt ON attempt.id = a.attempt_id
    #|WHERE a.id = $1
    #|FOR UPDATE OF attempt
  let target =
    // language = SQL
    #|SELECT id FROM pipeline_artifact WHERE id=$1 FOR UPDATE
  guard tx.query_opt(scope, params=[id]) is Some(row) else { return }
  if (row.get_name("kind") : String) == "cache" {
    tx.lock(CacheQuota(row.get_name("repository_id")))
  } else {
    tx.lock(ArtifactQuota(row.get_name("run_id")))
  }
  ignore(tx.query_opt(target, params=[id]))
}
