///|
pub async fn draft_matches(
  tx : @database.DbTransaction,
  release_id : Int64,
  revision : Int64,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM repository_release WHERE id=? AND draft=1 AND deleted=0 AND revision=?",
    params=[release_id, revision],
  )
  is Some(_)
}

///|
pub async fn asset_exists(
  tx : @database.DbTransaction,
  release_id : Int64,
  name : String,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM release_asset WHERE release_id=? AND name=? AND state<>'deleted'",
    params=[release_id, name],
  )
  is Some(_)
}

///|
pub async fn asset_count(
  tx : @database.DbTransaction,
  release_id : Int64,
) -> Int64 {
  (
    tx
    .query_one(
      "SELECT count(*) n FROM release_asset WHERE release_id=? AND state<>'deleted'",
      params=[release_id],
    )
    .get_name("n") : Int64)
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
  (
    tx
    .query_one(
      "INSERT INTO release_asset(release_id,name,label,media_type,state,commit_sha,storage_key,location,expires_ms) VALUES(?,?,?,?,'pending',?,?,?,?) RETURNING id",
      params=[release_id, name, label, media_type, sha, key, location, expires],
    )
    .get_name("id") : Int64)
}

///|
pub async fn abort_upload(
  c : @database.DbClient,
  id : Int64,
  expires : Int64,
) -> Unit {
  ignore(
    c.execute(
      "UPDATE release_asset SET state='deleted',expires_ms=? WHERE id=? AND state='pending'",
      params=[expires, id],
    ),
  )
}

///|
pub async fn complete_upload(
  tx : @database.DbTransaction,
  id : Int64,
  total : Int64,
  digest : String,
  now : Int64,
) -> Bool {
  tx.execute(
    "UPDATE release_asset SET state='ready',size=?,digest=? WHERE id=? AND state='pending' AND expires_ms>?",
    params=[total, digest, id, now],
  ) ==
  1
}

///|
pub async fn enqueue_part_cleanup(
  tx : @database.DbTransaction,
  location : String,
  key : String,
  now : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO release_blob_garbage(location,storage_key,kind,due_ms) VALUES(?,?,'object',?) ON CONFLICT DO NOTHING",
      params=[location, key, now],
    ),
  )
}

///|
pub async fn find_asset(
  c : @database.DbClient,
  repo : @domain.RepositoryId,
  id : Int64,
  drafts : Bool,
) -> Asset {
  let row = c.query_opt(
    "SELECT a.* FROM release_asset a JOIN repository_release r ON r.id=a.release_id WHERE a.id=? AND a.state='ready' AND r.repository_id=? AND r.deleted=0 AND (r.draft=0 OR ?=1)",
    params=[id, repo, drafts],
  )
  guard row is Some(row) else {
    raise @domain.NotFound(message="release asset not found")
  }
  asset(row)
}

///|
pub async fn is_draft(tx : @database.DbTransaction, release_id : Int64) -> Bool {
  tx.query_opt(
    "SELECT id FROM repository_release WHERE id=? AND draft=1 AND deleted=0",
    params=[release_id],
  )
  is Some(_)
}

///|
pub async fn delete_asset(
  tx : @database.DbTransaction,
  id : Int64,
  expires : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE release_asset SET state='deleted',expires_ms=? WHERE id=? AND state='ready'",
      params=[expires, id],
    ),
  )
}

///|
pub async fn expire_pending_assets(c : @database.DbClient, now : Int64) -> Unit {
  ignore(
    c.execute(
      "DELETE FROM release_asset WHERE (state='deleted' OR state='pending') AND expires_ms<=?",
      params=[now],
    ),
  )
}

///|
pub struct CleanupTask {
  id : Int64
  object_only : Bool
  location : String
  storage_key : String
}

///|
pub async fn due_cleanup_tasks(
  c : @database.DbClient,
  now : Int64,
) -> Array[CleanupTask] {
  c
  .query_all(
    "SELECT * FROM release_blob_garbage WHERE due_ms<=? ORDER BY due_ms,id LIMIT 100",
    params=[now],
  )
  .map(row => {
    id: row.get_name("id"),
    object_only: (row.get_name("kind") : String) == "object",
    location: row.get_name("location"),
    storage_key: row.get_name("storage_key"),
  })
}

///|
pub async fn finish_cleanup(c : @database.DbClient, id : Int64) -> Unit {
  ignore(c.execute("DELETE FROM release_blob_garbage WHERE id=?", params=[id]))
}

///|
pub async fn retry_cleanup(
  c : @database.DbClient,
  id : Int64,
  expires : Int64,
) -> Unit {
  ignore(
    c.execute("UPDATE release_blob_garbage SET due_ms=? WHERE id=?", params=[
      expires, id,
    ]),
  )
}
