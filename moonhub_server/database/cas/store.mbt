///|
pub(all) struct CasObjectRow {
  storage_scope : String
  oid : String
  size : Int64
  storage_location : String
  storage_key : String
  state : String
  created_at : Int64
  verified_at : Int64
}

///|
pub(all) struct RepoLfsObjectRow {
  repository_id : @ids.RepositoryId
  oid : String
  storage_scope : String
  size : Int64
  storage_location : String
  storage_key : String
  created_at : Int64
}

///|
pub(all) struct OrgCasObjectRow {
  organization_id : Int64
  service : String
  oid : String
  storage_scope : String
  size : Int64
  storage_location : String
  storage_key : String
  created_at : Int64
}

///|
pub(all) struct UploadSessionRow {
  id : Int64
  storage_scope : String
  repository_id : @ids.RepositoryId?
  organization_id : Int64?
  service : String?
  oid : String
  expected_size : Int64
  storage_location : String
  staging_key : String
  actor_id : Int64?
  expires_at_ms : Int64
  completed_at_ms : Int64?
}

///|
pub(all) struct CasScopeTokenRow {
  storage_scope : String
  oid : String
  actor_id : Int64?
  expires_at_ms : Int64
}

///|
pub(all) struct ManifestRow {
  storage_scope : String
  manifest_oid : String
  payload_json : String
  entry_count : Int64
  total_bytes : Int64
  created_at : Int64
}

///|
pub(all) struct CleanupIntentRow {
  id : Int64
  storage_location : String
  storage_key : String
  remove_after_ms : Int64
  attempts : Int64
}

///|
fn decode_cas_object(row : @pgclient.Row) -> CasObjectRow raise {
  {
    storage_scope: row.get_name("storage_scope"),
    oid: row.get_name("oid"),
    size: row.get_name("size"),
    storage_location: row.get_name("storage_location"),
    storage_key: row.get_name("storage_key"),
    state: row.get_name("state"),
    created_at: row.get_name("created_at"),
    verified_at: row.get_name("verified_at"),
  }
}

///|
fn decode_repo_lfs_object(row : @pgclient.Row) -> RepoLfsObjectRow raise {
  {
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    oid: row.get_name("oid"),
    storage_scope: row.get_name("storage_scope"),
    size: row.get_name("size"),
    storage_location: row.get_name("storage_location"),
    storage_key: row.get_name("storage_key"),
    created_at: row.get_name("created_at"),
  }
}

///|
fn decode_org_cas_object(row : @pgclient.Row) -> OrgCasObjectRow raise {
  {
    organization_id: row.get_name("organization_id"),
    service: row.get_name("service"),
    oid: row.get_name("oid"),
    storage_scope: row.get_name("storage_scope"),
    size: row.get_name("size"),
    storage_location: row.get_name("storage_location"),
    storage_key: row.get_name("storage_key"),
    created_at: row.get_name("created_at"),
  }
}

///|
fn decode_upload_session(row : @pgclient.Row) -> UploadSessionRow raise {
  let raw_repo_id : Int64? = row.get_name("repository_id")
  {
    id: row.get_name("id"),
    storage_scope: row.get_name("storage_scope"),
    repository_id: raw_repo_id.map(@ids.Id::new),
    organization_id: row.get_name("organization_id"),
    service: row.get_name("service"),
    oid: row.get_name("oid"),
    expected_size: row.get_name("expected_size"),
    storage_location: row.get_name("storage_location"),
    staging_key: row.get_name("staging_key"),
    actor_id: row.get_name("actor_id"),
    expires_at_ms: row.get_name("expires_at_ms"),
    completed_at_ms: row.get_name("completed_at_ms"),
  }
}

///|
pub async fn find_cas_object(
  client : @database.Database,
  storage_scope : String,
  oid : String,
) -> CasObjectRow? {
  let sql =
    // language = SQL
    #|SELECT storage_scope, oid, size, storage_location, storage_key, state, created_at, verified_at
    #|FROM cas_object
    #|WHERE storage_scope = $1
    #|  AND oid = $2
    #|  AND state = 'committed'
  match client.query_opt(sql, params=[storage_scope, oid]) {
    Some(row) => Some(decode_cas_object(row))
    None => None
  }
}

///|
pub async fn find_existing_cas_oids(
  client : @database.Database,
  storage_scope : String,
  oids : Array[String],
) -> Map[String, Int64] {
  if oids.is_empty() {
    return Map([])
  }
  let sql =
    // language = SQL
    #|SELECT oid, size
    #|FROM cas_object
    #|WHERE storage_scope = $1
    #|  AND state = 'committed'
    #|  AND oid = ANY($2::text[])
  let rows = client.query_all(sql, params=[storage_scope, oids])
  let found : Map[String, Int64] = Map([])
  for row in rows {
    let oid : String = row.get_name("oid")
    let size : Int64 = row.get_name("size")
    found[oid] = size
  }
  found
}

///|
pub async fn find_repo_lfs_object(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
  oid : String,
) -> RepoLfsObjectRow? {
  let sql =
    // language = SQL
    #|SELECT r.repository_id, r.oid, r.storage_scope, r.size,
    #|  c.storage_location, c.storage_key, r.created_at
    #|FROM repo_lfs_object r
    #|JOIN cas_object c ON c.storage_scope = r.storage_scope AND c.oid = r.oid
    #|WHERE r.repository_id = $1
    #|  AND r.oid = $2
    #|  AND c.state = 'committed'
  match client.query_opt(sql, params=[repository_id.0, oid]) {
    Some(row) => Some(decode_repo_lfs_object(row))
    None => None
  }
}

///|
pub async fn repo_lfs_total_bytes(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(size), 0)::bigint AS total
    #|FROM repo_lfs_object
    #|WHERE repository_id = $1
  (client.query_one(sql, params=[repository_id.0]).get_name("total") : Int64)
}

///|
pub async fn upsert_cas_and_bind_repo(
  tx : @database.DbTransaction,
  storage_scope : String,
  repository_id : @ids.RepositoryId,
  oid : String,
  size : Int64,
  storage_location : String,
  storage_key : String,
  actor_id : Int64?,
  now_ms : Int64,
) -> Unit {
  let cas_sql =
    // language = SQL
    #|INSERT INTO cas_object (
    #|  storage_scope, oid, size, storage_location, storage_key, state, created_at, verified_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5, 'committed', $6, $6)
    #|ON CONFLICT (storage_scope, oid) DO NOTHING
  ignore(
    tx.execute(cas_sql, params=[
      storage_scope, oid, size, storage_location, storage_key, now_ms,
    ]),
  )
  let bind_sql =
    // language = SQL
    #|INSERT INTO repo_lfs_object (
    #|  repository_id, oid, storage_scope, size, created_by_user_id, created_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|ON CONFLICT (repository_id, oid) DO NOTHING
  ignore(
    tx.execute(bind_sql, params=[
      repository_id.0,
      oid,
      storage_scope,
      size,
      actor_id,
      now_ms,
    ]),
  )
}

///|
pub async fn bind_repo_lfs_object(
  tx : @database.DbTransaction,
  repository_id : @ids.RepositoryId,
  oid : String,
  storage_scope : String,
  size : Int64,
  actor_id : Int64?,
  now_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repo_lfs_object (
    #|  repository_id, oid, storage_scope, size, created_by_user_id, created_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|ON CONFLICT (repository_id, oid) DO NOTHING
  ignore(
    tx.execute(sql, params=[
      repository_id.0,
      oid,
      storage_scope,
      size,
      actor_id,
      now_ms,
    ]),
  )
}

///|
pub async fn upsert_cas_object(
  tx : @database.DbTransaction,
  storage_scope : String,
  oid : String,
  size : Int64,
  storage_location : String,
  storage_key : String,
  now_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO cas_object (
    #|  storage_scope, oid, size, storage_location, storage_key, state, created_at, verified_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5, 'committed', $6, $6)
    #|ON CONFLICT (storage_scope, oid) DO NOTHING
  ignore(
    tx.execute(sql, params=[
      storage_scope, oid, size, storage_location, storage_key, now_ms,
    ]),
  )
}

///|
pub async fn find_org_cas_object(
  client : @database.Database,
  organization_id : Int64,
  service : String,
  oid : String,
) -> OrgCasObjectRow? {
  let sql =
    // language = SQL
    #|SELECT o.organization_id, o.service, o.oid, o.storage_scope, o.size,
    #|  c.storage_location, c.storage_key, o.created_at
    #|FROM org_cas_object o
    #|JOIN cas_object c ON c.storage_scope = o.storage_scope AND c.oid = o.oid
    #|WHERE o.organization_id = $1
    #|  AND o.service = $2
    #|  AND o.oid = $3
    #|  AND c.state = 'committed'
  match client.query_opt(sql, params=[organization_id, service, oid]) {
    Some(row) => Some(decode_org_cas_object(row))
    None => None
  }
}

///|
pub async fn org_cas_total_bytes(
  client : @database.Database,
  organization_id : Int64,
  service : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(size), 0)::bigint AS total
    #|FROM org_cas_object
    #|WHERE organization_id = $1
    #|  AND service = $2
  (
    client.query_one(sql, params=[organization_id, service]).get_name("total") :
    Int64)
}

///|
pub async fn bind_org_cas_object(
  tx : @database.DbTransaction,
  organization_id : Int64,
  service : String,
  oid : String,
  storage_scope : String,
  size : Int64,
  actor_id : Int64?,
  now_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO org_cas_object (
    #|  organization_id, service, oid, storage_scope, size, created_by_user_id, created_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7)
    #|ON CONFLICT (organization_id, service, oid) DO NOTHING
  ignore(
    tx.execute(sql, params=[
      organization_id, service, oid, storage_scope, size, actor_id, now_ms,
    ]),
  )
}

///|
pub async fn upsert_cas_and_bind_org(
  tx : @database.DbTransaction,
  storage_scope : String,
  organization_id : Int64,
  service : String,
  oid : String,
  size : Int64,
  storage_location : String,
  storage_key : String,
  actor_id : Int64?,
  now_ms : Int64,
) -> Unit {
  upsert_cas_object(
    tx, storage_scope, oid, size, storage_location, storage_key, now_ms,
  )
  bind_org_cas_object(
    tx, organization_id, service, oid, storage_scope, size, actor_id, now_ms,
  )
}

///|
pub async fn delete_org_cas_object(
  tx : @database.DbTransaction,
  organization_id : Int64,
  service : String,
  oid : String,
) -> Bool {
  let sql =
    // language = SQL
    #|DELETE FROM org_cas_object
    #|WHERE organization_id = $1
    #|  AND service = $2
    #|  AND oid = $3
  tx.execute(sql, params=[organization_id, service, oid]) == 1
}

///|
pub async fn create_org_upload_session(
  tx : @database.DbTransaction,
  token_hash : String,
  storage_scope : String,
  organization_id : Int64,
  service : String,
  oid : String,
  expected_size : Int64,
  storage_location : String,
  staging_key : String,
  actor_id : Int64?,
  expires_at_ms : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO cas_upload_session (
    #|  token_hash, storage_scope, organization_id, service, oid, expected_size,
    #|  storage_location, staging_key, actor_id, expires_at_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
    #|RETURNING id
  (
    tx
    .query_one(sql, params=[
      token_hash, storage_scope, organization_id, service, oid, expected_size, storage_location,
      staging_key, actor_id, expires_at_ms,
    ])
    .get_name("id") : Int64)
}

///|
pub async fn find_latest_open_org_session(
  client : @database.Database,
  organization_id : Int64,
  service : String,
  storage_scope : String,
  oid : String,
  now_ms : Int64,
) -> UploadSessionRow? {
  let sql =
    // language = SQL
    #|SELECT id, storage_scope, repository_id, organization_id, service, oid, expected_size,
    #|  storage_location, staging_key, actor_id, expires_at_ms, completed_at_ms
    #|FROM cas_upload_session
    #|WHERE organization_id = $1
    #|  AND service = $2
    #|  AND storage_scope = $3
    #|  AND oid = $4
    #|  AND completed_at_ms IS NULL
    #|  AND expires_at_ms > $5
    #|ORDER BY id DESC
    #|LIMIT 1
  match
    client.query_opt(sql, params=[
      organization_id, service, storage_scope, oid, now_ms,
    ]) {
    Some(row) => Some(decode_upload_session(row))
    None => None
  }
}

///|
pub async fn create_upload_session(
  tx : @database.DbTransaction,
  token_hash : String,
  storage_scope : String,
  repository_id : @ids.RepositoryId,
  oid : String,
  expected_size : Int64,
  storage_location : String,
  staging_key : String,
  actor_id : Int64?,
  expires_at_ms : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO cas_upload_session (
    #|  token_hash, storage_scope, repository_id, oid, expected_size,
    #|  storage_location, staging_key, actor_id, expires_at_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
    #|RETURNING id
  (
    tx
    .query_one(sql, params=[
      token_hash,
      storage_scope,
      repository_id.0,
      oid,
      expected_size,
      storage_location,
      staging_key,
      actor_id,
      expires_at_ms,
    ])
    .get_name("id") : Int64)
}

///|
pub async fn find_upload_session_by_hash(
  client : @database.Database,
  token_hash : String,
) -> UploadSessionRow? {
  let sql =
    // language = SQL
    #|SELECT id, storage_scope, repository_id, organization_id, service, oid, expected_size,
    #|  storage_location, staging_key, actor_id, expires_at_ms, completed_at_ms
    #|FROM cas_upload_session
    #|WHERE token_hash = $1
  match client.query_opt(sql, params=[token_hash]) {
    Some(row) => Some(decode_upload_session(row))
    None => None
  }
}

///|
pub async fn find_latest_open_session(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
  storage_scope : String,
  oid : String,
  now_ms : Int64,
) -> UploadSessionRow? {
  let sql =
    // language = SQL
    #|SELECT id, storage_scope, repository_id, organization_id, service, oid, expected_size,
    #|  storage_location, staging_key, actor_id, expires_at_ms, completed_at_ms
    #|FROM cas_upload_session
    #|WHERE repository_id = $1
    #|  AND storage_scope = $2
    #|  AND oid = $3
    #|  AND completed_at_ms IS NULL
    #|  AND expires_at_ms > $4
    #|ORDER BY id DESC
    #|LIMIT 1
  match
    client.query_opt(sql, params=[repository_id.0, storage_scope, oid, now_ms]) {
    Some(row) => Some(decode_upload_session(row))
    None => None
  }
}

///|
pub async fn complete_upload_session(
  tx : @database.DbTransaction,
  id : Int64,
  completed_at_ms : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE cas_upload_session
    #|SET completed_at_ms = $1
    #|WHERE id = $2
    #|  AND completed_at_ms IS NULL
  tx.execute(sql, params=[completed_at_ms, id]) == 1
}

///|
pub async fn save_manifest(
  tx : @database.DbTransaction,
  storage_scope : String,
  manifest_oid : String,
  payload_json : String,
  entry_count : Int64,
  total_bytes : Int64,
  created_at : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO cas_manifest (
    #|  storage_scope, manifest_oid, payload_json, entry_count, total_bytes, created_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|ON CONFLICT (storage_scope, manifest_oid) DO NOTHING
  ignore(
    tx.execute(sql, params=[
      storage_scope, manifest_oid, payload_json, entry_count, total_bytes, created_at,
    ]),
  )
}

///|
pub async fn find_manifest(
  client : @database.Database,
  storage_scope : String,
  manifest_oid : String,
) -> ManifestRow? {
  let sql =
    // language = SQL
    #|SELECT storage_scope, manifest_oid, payload_json, entry_count, total_bytes, created_at
    #|FROM cas_manifest
    #|WHERE storage_scope = $1
    #|  AND manifest_oid = $2
  match client.query_opt(sql, params=[storage_scope, manifest_oid]) {
    Some(row) =>
      Some({
        storage_scope: row.get_name("storage_scope"),
        manifest_oid: row.get_name("manifest_oid"),
        payload_json: row.get_name("payload_json"),
        entry_count: row.get_name("entry_count"),
        total_bytes: row.get_name("total_bytes"),
        created_at: row.get_name("created_at"),
      })
    None => None
  }
}

///|
pub async fn enqueue_cleanup_intent(
  tx : @database.DbTransaction,
  storage_location : String,
  storage_key : String,
  remove_after_ms : Int64,
  now_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO cas_cleanup_intent (storage_location, storage_key, remove_after_ms, created_at)
    #|VALUES ($1, $2, $3, $4)
  ignore(
    tx.execute(sql, params=[
      storage_location, storage_key, remove_after_ms, now_ms,
    ]),
  )
}

///|
pub async fn sweep_expired_upload_sessions(
  tx : @database.DbTransaction,
  now_ms : Int64,
  limit : Int32,
) -> Int32 {
  let sql =
    // language = SQL
    #|WITH expired AS (
    #|  SELECT id, storage_scope, oid, storage_location, staging_key
    #|  FROM cas_upload_session
    #|  WHERE completed_at_ms IS NULL
    #|    AND expires_at_ms <= $1
    #|  ORDER BY id
    #|  LIMIT $2
    #|  FOR UPDATE SKIP LOCKED
    #|), deleted AS (
    #|  DELETE FROM cas_upload_session s
    #|  USING expired e
    #|  WHERE s.id = e.id
    #|  RETURNING e.storage_scope, e.oid, e.storage_location, e.staging_key
    #|), enqueued AS (
    #|  INSERT INTO cas_cleanup_intent (storage_location, storage_key, remove_after_ms, created_at)
    #|  SELECT d.storage_location, d.staging_key, $1, $1
    #|  FROM deleted d
    #|  WHERE NOT EXISTS (
    #|    SELECT 1 FROM cas_object c
    #|    WHERE c.storage_scope = d.storage_scope
    #|      AND c.oid = d.oid
    #|      AND c.storage_key = d.staging_key
    #|  )
    #|  AND NOT EXISTS (
    #|    SELECT 1 FROM cas_upload_session active
    #|    WHERE active.storage_scope = d.storage_scope
    #|      AND active.oid = d.oid
    #|      AND active.staging_key = d.staging_key
    #|      AND active.completed_at_ms IS NULL
    #|      AND active.expires_at_ms > $1
    #|  )
    #|)
    #|SELECT COUNT(*) AS swept FROM deleted
  (
    tx.query_one(sql, params=[now_ms, limit.to_int64()]).get_name("swept") :
    Int64).to_int()
}

///|
pub async fn sweep_unreferenced_objects(
  tx : @database.DbTransaction,
  now_ms : Int64,
  grace_ms : Int64,
  cleanup_delay_ms : Int64,
  limit : Int32,
) -> Int32 {
  let cutoff = now_ms - grace_ms
  let remove_after = now_ms + cleanup_delay_ms
  let sql =
    // language = SQL
    #|WITH candidates AS (
    #|  SELECT c.storage_scope, c.oid, c.storage_location, c.storage_key
    #|  FROM cas_object c
    #|  WHERE c.state = 'committed'
    #|    AND c.created_at <= $1
    #|    AND NOT EXISTS (
    #|      SELECT 1 FROM repo_lfs_object r
    #|      WHERE r.storage_scope = c.storage_scope
    #|        AND r.oid = c.oid
    #|    )
    #|    AND NOT EXISTS (
    #|      SELECT 1 FROM org_cas_object o
    #|      WHERE o.storage_scope = c.storage_scope
    #|        AND o.oid = c.oid
    #|    )
    #|    AND NOT EXISTS (
    #|      SELECT 1 FROM attachment a
    #|      WHERE a.cas_storage_scope = c.storage_scope
    #|        AND a.sha256 = c.oid
    #|    )
    #|    AND NOT EXISTS (
    #|      SELECT 1 FROM cas_upload_session s
    #|      WHERE s.storage_scope = c.storage_scope
    #|        AND s.oid = c.oid
    #|        AND s.completed_at_ms IS NULL
    #|        AND s.expires_at_ms > $2
    #|    )
    #|  ORDER BY c.created_at
    #|  LIMIT $3
    #|  FOR UPDATE OF c SKIP LOCKED
    #|), removed AS (
    #|  DELETE FROM cas_object c
    #|  USING candidates cand
    #|  WHERE c.storage_scope = cand.storage_scope
    #|    AND c.oid = cand.oid
    #|  RETURNING cand.storage_location, cand.storage_key
    #|), enqueued AS (
    #|  INSERT INTO cas_cleanup_intent (storage_location, storage_key, remove_after_ms, created_at)
    #|  SELECT r.storage_location, r.storage_key, $4, $2
    #|  FROM removed r
    #|  WHERE r.storage_location <> 'xet'
    #|)
    #|SELECT COUNT(*) AS swept FROM removed
  (
    tx
    .query_one(sql, params=[cutoff, now_ms, limit.to_int64(), remove_after])
    .get_name("swept") : Int64).to_int()
}

///|
pub async fn due_cleanup_intents(
  client : @database.Database,
  now_ms : Int64,
  limit : Int32,
) -> Array[CleanupIntentRow] {
  let sql =
    // language = SQL
    #|SELECT id, storage_location, storage_key, remove_after_ms, attempts
    #|FROM cas_cleanup_intent
    #|WHERE remove_after_ms <= $1
    #|ORDER BY remove_after_ms, id
    #|LIMIT $2
  client
  .query_all(sql, params=[now_ms, limit.to_int64()])
  .map(row => {
    id: row.get_name("id"),
    storage_location: row.get_name("storage_location"),
    storage_key: row.get_name("storage_key"),
    remove_after_ms: row.get_name("remove_after_ms"),
    attempts: row.get_name("attempts"),
  })
}

///|
pub async fn complete_cleanup_intent(
  client : @database.Database,
  id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM cas_cleanup_intent
    #|WHERE id = $1
  ignore(client.execute(sql, params=[id]))
}

///|
pub async fn fail_cleanup_intent(
  client : @database.Database,
  id : Int64,
  next_after_ms : Int64,
  error : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE cas_cleanup_intent
    #|SET attempts = attempts + 1,
    #|  remove_after_ms = $1,
    #|  last_error = $2
    #|WHERE id = $3
  ignore(client.execute(sql, params=[next_after_ms, error, id]))
}

///|
pub(all) struct LfsTokenRow {
  kind : String
  repository_id : @ids.RepositoryId
  actor_id : Int64?
  deploy_key_id : Int64?
  operation : String
  oid : String?
  expires_at_ms : Int64
}

///|
pub async fn create_lfs_token(
  tx : @database.DbTransaction,
  token_hash : String,
  kind : String,
  repository_id : @ids.RepositoryId,
  actor_id : Int64?,
  deploy_key_id : Int64?,
  operation : String,
  oid : String?,
  expires_at_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO cas_lfs_token (
    #|  token_hash, kind, repository_id, actor_id, deploy_key_id, operation, oid, expires_at_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
  ignore(
    tx.execute(sql, params=[
      token_hash,
      kind,
      repository_id.0,
      actor_id,
      deploy_key_id,
      operation,
      oid,
      expires_at_ms,
    ]),
  )
}

///|
pub async fn find_lfs_token_by_hash(
  client : @database.Database,
  token_hash : String,
) -> LfsTokenRow? {
  let sql =
    // language = SQL
    #|SELECT kind, repository_id, actor_id, deploy_key_id, operation, oid, expires_at_ms
    #|FROM cas_lfs_token
    #|WHERE token_hash = $1
  match client.query_opt(sql, params=[token_hash]) {
    Some(row) =>
      Some({
        kind: row.get_name("kind"),
        repository_id: @ids.Id::new(row.get_name("repository_id")),
        actor_id: row.get_name("actor_id"),
        deploy_key_id: row.get_name("deploy_key_id"),
        operation: row.get_name("operation"),
        oid: row.get_name("oid"),
        expires_at_ms: row.get_name("expires_at_ms"),
      })
    None => None
  }
}

///|
pub async fn sweep_expired_lfs_tokens(
  tx : @database.DbTransaction,
  now_ms : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM cas_lfs_token
    #|WHERE expires_at_ms <= $1
  tx.execute(sql, params=[now_ms])
}

///|
pub async fn create_scope_token(
  tx : @database.DbTransaction,
  token_hash : String,
  storage_scope : String,
  oid : String,
  actor_id : Int64?,
  expires_at_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO cas_scope_token (
    #|  token_hash, storage_scope, oid, actor_id, expires_at_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5)
  ignore(
    tx.execute(sql, params=[
      token_hash, storage_scope, oid, actor_id, expires_at_ms,
    ]),
  )
}

///|
pub async fn find_scope_token_by_hash(
  client : @database.Database,
  token_hash : String,
) -> CasScopeTokenRow? {
  let sql =
    // language = SQL
    #|SELECT storage_scope, oid, actor_id, expires_at_ms
    #|FROM cas_scope_token
    #|WHERE token_hash = $1
  match client.query_opt(sql, params=[token_hash]) {
    Some(row) =>
      Some({
        storage_scope: row.get_name("storage_scope"),
        oid: row.get_name("oid"),
        actor_id: row.get_name("actor_id"),
        expires_at_ms: row.get_name("expires_at_ms"),
      })
    None => None
  }
}

///|
pub async fn sweep_expired_scope_tokens(
  tx : @database.DbTransaction,
  now_ms : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM cas_scope_token
    #|WHERE expires_at_ms <= $1
  tx.execute(sql, params=[now_ms])
}

///|
pub async fn active_user_name_key(
  client : @database.Database,
  user_id : Int64,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT name_key
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active'
  match client.query_opt(sql, params=[user_id]) {
    Some(row) => Some(row.get_name("name_key"))
    None => None
  }
}

///|
pub async fn find_repository_scope(
  client : @database.Database,
  owner : String,
  name : String,
) -> (@ids.RepositoryId, Int64)? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.namespace_id AS team_id
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE n.name_key = $1
    #|  AND r.name = $2
    #|  AND r.ready = TRUE
  match client.query_opt(sql, params=[owner, name]) {
    Some(row) =>
      Some((@ids.Id::new(row.get_name("id")), row.get_name("team_id")))
    None => None
  }
}

///|
pub async fn deploy_key_valid(
  client : @database.Database,
  deploy_key_id : Int64,
  repository_id : @ids.RepositoryId,
  require_write : Bool,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1 AS ok
    #|FROM repository_deploy_key k
    #|JOIN repository r ON r.id = k.repository_id
    #|WHERE k.id = $1
    #|  AND k.repository_id = $2
    #|  AND k.revoked_at IS NULL
    #|  AND r.ready = TRUE
    #|  AND (NOT $3 OR k.write_access = TRUE)
  client.query_opt(sql, params=[deploy_key_id, repository_id.0, require_write])
  is Some(_)
}
