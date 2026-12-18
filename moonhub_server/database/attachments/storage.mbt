///|
pub async fn reserve_upload(
  tx : @database.DbTransaction,
  id : String,
  repo : @domain.RepositoryId,
  user : @domain.UserId,
  filename : String,
  media_type : String,
  byte_size : Int64,
  digest : String,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO attachment(id, repository_id, uploader_id, filename, media_type, byte_size, sha256) VALUES (?, ?, ?, ?, ?, ?, ?)",
      params=[id, repo, user, filename, media_type, byte_size, digest],
    ),
  )
}

///|
pub async fn discard_upload(client : @database.DbClient, id : String) -> Unit {
  ignore(
    client.execute("DELETE FROM attachment WHERE id = ? AND ready = 0", params=[
      id,
    ]),
  )
}

///|
pub async fn mark_ready(tx : @database.DbTransaction, id : String) -> Unit {
  ignore(
    tx.execute("UPDATE attachment SET ready = 1 WHERE id = ?", params=[id]),
  )
}

///|
pub async fn download_metadata(
  client : @database.DbClient,
  id : String,
  repo : @domain.RepositoryId,
  user : @domain.UserId,
) -> (String, String) {
  guard client.query_opt(
      "SELECT filename, media_type FROM attachment a WHERE id = ? AND repository_id = ? AND ready = 1 AND (uploader_id = ? OR EXISTS (SELECT 1 FROM attachment_reference r WHERE r.attachment_id = a.id))",
      params=[id, repo, user],
    )
    is Some(row) else {
    raise @domain.NotFound(message="attachment not found")
  }
  (row.get_name("filename"), row.get_name("media_type"))
}

///|
pub async fn expire_unclaimed(tx : @database.DbTransaction) -> Unit {
  ignore(
    tx.execute(
      "DELETE FROM attachment WHERE id IN (SELECT a.id FROM attachment a WHERE a.claimed=0 AND (a.ready=2 OR a.created_at<datetime('now','-1 day')) AND NOT EXISTS (SELECT 1 FROM attachment_reference r WHERE r.attachment_id=a.id) LIMIT 100)",
    ),
  )
}
