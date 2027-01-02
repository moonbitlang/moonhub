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
  cas_storage_scope? : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO attachment (id, repository_id, uploader_id, filename, media_type, byte_size, sha256, cas_storage_scope)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
  ignore(
    tx.execute(sql, params=[
      id,
      repo.0,
      user.0,
      filename,
      media_type,
      byte_size,
      digest,
      cas_storage_scope,
    ]),
  )
}

///|
pub async fn discard_upload(client : @database.Database, id : String) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM attachment
    #|WHERE id = $1
    #|  AND ready = 0
  ignore(client.execute(sql, params=[id]))
}

///|
pub async fn mark_ready(tx : @database.DbTransaction, id : String) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE attachment
    #|SET ready = 1
    #|WHERE id = $1
  ignore(tx.execute(sql, params=[id]))
}

///|
pub async fn download_metadata(
  client : @database.Database,
  id : String,
  repo : @domain.RepositoryId,
  user : @domain.UserId,
) -> (String, String, String, String?)? {
  let sql =
    // language = SQL
    #|SELECT filename, media_type, sha256, cas_storage_scope
    #|FROM attachment a
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND ready = 1
    #|  AND (
    #|    uploader_id = $3
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM attachment_reference r
    #|      WHERE r.attachment_id = a.id
    #|    )
    #|  )
  guard client.query_opt(sql, params=[id, repo.0, user.0]) is Some(row) else {
    return None
  }
  Some(
    (
      row.get_name("filename"),
      row.get_name("media_type"),
      row.get_name("sha256"),
      row.get_name("cas_storage_scope"),
    ),
  )
}

///|
pub async fn expire_unclaimed(tx : @database.DbTransaction) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM attachment
    #|WHERE id IN (
    #|  SELECT a.id
    #|  FROM attachment a
    #|  WHERE a.claimed = FALSE
    #|    AND (
    #|      a.ready = 2
    #|      OR a.created_at < to_char(
    #|        clock_timestamp() AT TIME ZONE 'UTC' + interval '-1 day',
    #|        'YYYY-MM-DD HH24:MI:SS'
    #|      )
    #|    )
    #|    AND NOT EXISTS (
    #|      SELECT 1
    #|      FROM attachment_reference r
    #|      WHERE r.attachment_id = a.id
    #|    )
    #|  ORDER BY a.id LIMIT 100 FOR UPDATE SKIP LOCKED
    #|)
  ignore(tx.execute(sql))
}
