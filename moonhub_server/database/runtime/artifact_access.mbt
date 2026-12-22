///|
pub struct ArtifactAccess {
  runtime_hash : String
  attempt_id : @ids.AttemptId
  run_id : @ids.RunId
  repository_id : @domain.RepositoryId
  origin : String
}

///|
pub async fn artifact_access(
  tx : @database.DbReadSnapshot,
  hash : String,
  now : Int64,
) -> ArtifactAccess? {
  let sql =
    // language = SQL
    #|SELECT runtime.attempt_id, runtime.origin, live.run_id,
    #|  live.repository_id
    #|FROM pipeline_artifact_runtime runtime
    #|JOIN (
    $|  \{running_attempt_sql}
    #|) live ON live.id = runtime.attempt_id
    #|  AND live.execution_id = runtime.execution_id
    #|WHERE runtime.token_hash = $2
    #|  AND runtime.expires_ms > $1
    #|  AND live.authorized
  let grant = tx.query_opt(sql, params=[now, hash])
  guard grant is Some(grant) else { return None }
  Some({
    runtime_hash: hash,
    attempt_id: @ids.Id::new(grant.get_name("attempt_id")),
    run_id: @ids.Id::new(grant.get_name("run_id")),
    repository_id: @ids.Id::new(grant.get_name("repository_id")),
    origin: grant.get_name("origin"),
  })
}

///|
pub struct BlobGrant {
  id : Int64
  kind : String
  repository_id : @ids.RepositoryId
  run_id : @ids.RunId
  attempt_id : @ids.AttemptId
  live_attempt_id : @ids.AttemptId
  live_run_id : @ids.RunId
  reused_by_live_run : Bool
  cache_scope : String?
  scope : String?
  base_scope : String?
  default_scope : String?
  old_file : String?
  old_digest : String?
  old_size : Int64
  storage_key : String
  storage_location : String
  state : String
  generation : String
  size : Int64
  digest : String
  block_order : String
}

///|
pub(all) enum BlobGrantLookup {
  InvalidCapability
  ScopeMismatch
  Granted(BlobGrant)
}

///|
pub async fn blob_grant(
  tx : @database.DbReadSnapshot,
  id : Int64,
  hash : String,
  operation : String,
  now : Int64,
  block : String,
) -> BlobGrantLookup {
  let sql =
    // language = SQL
    #|SELECT
    #|  art.*,
    #|  live.id AS live_attempt_id,
    #|  live.run_id AS live_run_id,
    #|  (
    #|    $4 = 'read'
    #|    AND art.kind = 'artifact'
    #|    AND art.run_id <> live.run_id
    #|    AND EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_job consumer
    #|      JOIN pipeline_job_reuse reuse ON reuse.job_id = consumer.id
    #|      JOIN pipeline_job source ON source.id = reuse.source_job_id
    #|      JOIN pipeline_job_attempt producer ON producer.job_id = source.id
    #|      WHERE consumer.run_id = live.run_id
    #|        AND source.run_id = art.run_id
    #|        AND producer.id = art.attempt_id
    #|    )
    #|  ) AS reused_by_live_run,
    #|  COALESCE(loc.location, 'legacy-fs') AS storage_location,
    #|  old.file_key AS old_file,
    #|  old.digest AS old_digest,
    #|  COALESCE(old.size, 0) AS old_size,
    #|  cache.scope AS cache_scope,
    #|  scopes.scope,
    #|  scopes.base_scope,
    #|  scopes.default_scope
    #|FROM pipeline_artifact_capability cap
    #|JOIN pipeline_artifact_runtime runtime ON runtime.token_hash = cap.runtime_hash
    #|JOIN (
    $|  \{running_attempt_sql}
    #|) live ON live.id = runtime.attempt_id
    #|  AND live.execution_id = runtime.execution_id
    #|  AND live.authorized
    #|LEFT JOIN pipeline_artifact art ON art.id = cap.artifact_id
    #|  AND art.repository_id = live.repository_id
    #|  AND art.state <> 'deleted'
    #|  AND art.expires_ms > $1
    #|LEFT JOIN pipeline_artifact_location loc ON loc.artifact_id = art.id
    #|LEFT JOIN pipeline_artifact_block old ON old.artifact_id = art.id
    #|  AND old.block_id = $5
    #|LEFT JOIN pipeline_cache cache ON cache.artifact_id = art.id
    #|  AND cache.state <> 'deleted'
    #|LEFT JOIN pipeline_cache_scope scopes ON scopes.run_id = live.run_id
    #|WHERE cap.token_hash = $2
    #|  AND cap.artifact_id = $3
    #|  AND cap.operation = $4
    #|  AND cap.expires_ms > $1
    #|  AND runtime.expires_ms > $1
  let row = tx.query_opt(sql, params=[now, hash, id, operation, block])
  guard row is Some(row) else { return InvalidCapability }
  guard (row.get_name("id") : Int64?) is Some(_) else { return ScopeMismatch }
  Granted({
    id: row.get_name("id"),
    kind: row.get_name("kind"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    run_id: @ids.Id::new(row.get_name("run_id")),
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
    live_attempt_id: @ids.Id::new(row.get_name("live_attempt_id")),
    live_run_id: @ids.Id::new(row.get_name("live_run_id")),
    reused_by_live_run: row.get_name("reused_by_live_run"),
    cache_scope: row.get_name("cache_scope"),
    scope: row.get_name("scope"),
    base_scope: row.get_name("base_scope"),
    default_scope: row.get_name("default_scope"),
    old_file: row.get_name("old_file"),
    old_digest: row.get_name("old_digest"),
    old_size: row.get_name("old_size"),
    storage_key: row.get_name("storage_key"),
    storage_location: row.get_name("storage_location"),
    state: row.get_name("state"),
    generation: row.get_name("generation"),
    size: row.get_name("size"),
    digest: row.get_name("digest"),
    block_order: row.get_name("block_order"),
  })
}
