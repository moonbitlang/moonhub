///|
pub async fn draft_matches(
  tx : @database.DbTransaction,
  release_id : Int64,
  revision : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_release
    #|WHERE id = $1
    #|  AND draft = TRUE
    #|  AND deleted = FALSE
    #|  AND revision = $2
    #|FOR UPDATE
  tx.query_opt(sql, params=[release_id, revision]) is Some(_)
}

///|
pub async fn asset_exists(
  tx : @database.DbTransaction,
  release_id : Int64,
  name : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM release_asset
    #|WHERE release_id = $1
    #|  AND name = $2
    #|  AND state <> 'deleted'
  tx.query_opt(sql, params=[release_id, name]) is Some(_)
}

///|
pub async fn asset_count(
  tx : @database.DbTransaction,
  release_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM release_asset
    #|WHERE release_id = $1
    #|  AND state <> 'deleted'
  (tx.query_one(sql, params=[release_id]).get_name("n") : Int64)
}

///|
pub async fn reserve_asset(
  tx : @database.DbTransaction,
  release_id : Int64,
  name : String,
  label : String,
  media_type : String,
  sha : String,
  key : String,
  location : String,
  expires : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO release_asset (
    #|  release_id,
    #|  name,
    #|  label,
    #|  media_type,
    #|  state,
    #|  commit_sha,
    #|  storage_key,
    #|  location,
    #|  expires_ms
    #|)
    #|VALUES ($1, $2, $3, $4, 'pending', $5, $6, $7, $8)
    #|RETURNING id
  (
    tx
    .query_one(sql, params=[
      release_id, name, label, media_type, sha, key, location, expires,
    ])
    .get_name("id") : Int64)
}

///|
pub async fn abort_upload(
  c : @database.Database,
  id : Int64,
  expires : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE release_asset
    #|SET state = 'deleted',
    #|  expires_ms = $1
    #|WHERE id = $2
    #|  AND state = 'pending'
  ignore(c.execute(sql, params=[expires, id]))
}

///|
pub async fn complete_upload(
  tx : @database.DbTransaction,
  id : Int64,
  total : Int64,
  digest : String,
  now : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE release_asset
    #|SET state = 'ready',
    #|  size = $1,
    #|  digest = $2
    #|WHERE id = $3
    #|  AND state = 'pending'
    #|  AND expires_ms > $4
  tx.execute(sql, params=[total, digest, id, now]) == 1
}

///|
pub async fn enqueue_part_cleanup(
  tx : @database.DbTransaction,
  location : String,
  key : String,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO release_blob_garbage (location, storage_key, kind, due_ms)
    #|VALUES ($1, $2, 'object', $3)
    #|ON CONFLICT DO NOTHING
  ignore(tx.execute(sql, params=[location, key, now]))
}

///|
pub async fn find_asset(
  c : @database.Database,
  repo : @domain.RepositoryId,
  id : Int64,
  drafts : Bool,
) -> Asset? {
  let sql =
    // language = SQL
    #|SELECT a.*
    #|FROM release_asset a
    #|JOIN repository_release r ON r.id = a.release_id
    #|WHERE a.id = $1
    #|  AND a.state = 'ready'
    #|  AND r.repository_id = $2
    #|  AND r.deleted = FALSE
    #|  AND (r.draft = FALSE OR $3)
  let row = c.query_opt(sql, params=[id, repo.0, drafts])
  guard row is Some(row) else { return None }
  Some(asset(row))
}

///|
pub async fn is_draft(tx : @database.DbTransaction, release_id : Int64) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_release
    #|WHERE id = $1
    #|  AND draft = TRUE
    #|  AND deleted = FALSE
    #|FOR UPDATE
  tx.query_opt(sql, params=[release_id]) is Some(_)
}

///|
pub async fn delete_asset(
  tx : @database.DbTransaction,
  id : Int64,
  expires : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE release_asset
    #|SET state = 'deleted',
    #|  expires_ms = $1
    #|WHERE id = $2
    #|  AND state = 'ready'
  ignore(tx.execute(sql, params=[expires, id]))
}

///|
pub async fn expire_pending_assets(c : @database.Database, now : Int64) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM release_asset
    #|WHERE (state = 'deleted' OR state = 'pending')
    #|  AND expires_ms <= $1
  ignore(c.execute(sql, params=[now]))
}

///|
pub struct CleanupTask {
  lease : Int64
  id : Int64
  object_only : Bool
  location : String
  storage_key : String
}

///|
pub async fn due_cleanup_tasks(
  c : @database.Database,
  now : Int64,
) -> Array[CleanupTask] {
  let sql =
    // language = SQL
    #|WITH due AS (SELECT id
    #|FROM release_blob_garbage
    #|WHERE due_ms <= $1
    #|ORDER BY due_ms, id
    #|LIMIT 100 FOR UPDATE SKIP LOCKED)
    #|UPDATE release_blob_garbage g SET due_ms=$1::bigint+60000
    #|FROM due WHERE g.id=due.id RETURNING g.*
  c
  .query_all(sql, params=[now])
  .map(row => {
    lease: row.get_name("due_ms"),
    id: row.get_name("id"),
    object_only: (row.get_name("kind") : String) == "object",
    location: row.get_name("location"),
    storage_key: row.get_name("storage_key"),
  })
}

///|
pub async fn finish_cleanup(
  c : @database.Database,
  id : Int64,
  lease : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM release_blob_garbage
    #|WHERE id = $1 AND due_ms=$2
  ignore(c.execute(sql, params=[id, lease]))
}

///|
pub async fn retry_cleanup(
  c : @database.Database,
  id : Int64,
  expires : Int64,
  lease : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE release_blob_garbage
    #|SET due_ms = $1
    #|WHERE id = $2 AND due_ms=$3
  ignore(c.execute(sql, params=[expires, id, lease]))
}
