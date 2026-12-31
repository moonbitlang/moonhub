///|
pub(all) struct XetXorbRow {
  storage_scope : String
  xorb_oid : String
  byte_size : Int64
  raw_bytes : Int64
  chunk_count : Int32
  storage_location : String
  storage_key : String
  created_at : Int64
}

///|
pub(all) struct XetChunkRow {
  chunk_hash : String
  xorb_oid : String
  chunk_index : Int32
  byte_offset : Int32
  stored_len : Int32
  raw_len : Int32
  codec : String
}

///|
pub(all) struct XetReconstructionRow {
  storage_scope : String
  file_oid : String
  total_size : Int64
  terms_json : String
  created_at : Int64
}

///|
pub(all) struct XetXorbSessionRow {
  id : Int64
  storage_scope : String
  repository_id : @ids.RepositoryId
  xorb_oid : String
  expected_size : Int64
  storage_location : String
  staging_key : String
  actor_id : Int64?
  expires_at_ms : Int64
  completed_at_ms : Int64?
}

///|
pub(all) struct XetDownloadTokenRow {
  repository_id : @ids.RepositoryId
  storage_scope : String
  xorb_oid : String
  expires_at_ms : Int64
}

///|
pub async fn find_xet_xorb(
  client : @database.Database,
  storage_scope : String,
  xorb_oid : String,
) -> XetXorbRow? {
  let sql =
    // language = SQL
    #|SELECT storage_scope, xorb_oid, byte_size, raw_bytes, chunk_count,
    #|  storage_location, storage_key, created_at
    #|FROM cas_xet_xorb
    #|WHERE storage_scope = $1
    #|  AND xorb_oid = $2
  match client.query_opt(sql, params=[storage_scope, xorb_oid]) {
    Some(row) =>
      Some({
        storage_scope: row.get_name("storage_scope"),
        xorb_oid: row.get_name("xorb_oid"),
        byte_size: row.get_name("byte_size"),
        raw_bytes: row.get_name("raw_bytes"),
        chunk_count: row.get_name("chunk_count"),
        storage_location: row.get_name("storage_location"),
        storage_key: row.get_name("storage_key"),
        created_at: row.get_name("created_at"),
      })
    None => None
  }
}

///|
pub async fn find_xet_xorbs(
  client : @database.Database,
  storage_scope : String,
  xorb_oids : Array[String],
) -> Map[String, XetXorbRow] {
  if xorb_oids.is_empty() {
    return Map([])
  }
  let sql =
    // language = SQL
    #|SELECT storage_scope, xorb_oid, byte_size, raw_bytes, chunk_count,
    #|  storage_location, storage_key, created_at
    #|FROM cas_xet_xorb
    #|WHERE storage_scope = $1
    #|  AND xorb_oid = ANY($2::text[])
  let rows = client.query_all(sql, params=[storage_scope, xorb_oids])
  let out : Map[String, XetXorbRow] = Map([])
  for row in rows {
    let oid : String = row.get_name("xorb_oid")
    out[oid] = {
      storage_scope: row.get_name("storage_scope"),
      xorb_oid: oid,
      byte_size: row.get_name("byte_size"),
      raw_bytes: row.get_name("raw_bytes"),
      chunk_count: row.get_name("chunk_count"),
      storage_location: row.get_name("storage_location"),
      storage_key: row.get_name("storage_key"),
      created_at: row.get_name("created_at"),
    }
  }
  out
}

///|
pub async fn find_xet_chunks(
  client : @database.Database,
  storage_scope : String,
  chunk_hashes : Array[String],
) -> Map[String, XetChunkRow] {
  if chunk_hashes.is_empty() {
    return Map([])
  }
  let sql =
    // language = SQL
    #|SELECT chunk_hash, xorb_oid, chunk_index, byte_offset, stored_len, raw_len, codec
    #|FROM cas_xet_chunk
    #|WHERE storage_scope = $1
    #|  AND chunk_hash = ANY($2::text[])
  let rows = client.query_all(sql, params=[storage_scope, chunk_hashes])
  let found : Map[String, XetChunkRow] = Map([])
  for row in rows {
    let hash : String = row.get_name("chunk_hash")
    found[hash] = {
      chunk_hash: hash,
      xorb_oid: row.get_name("xorb_oid"),
      chunk_index: row.get_name("chunk_index"),
      byte_offset: row.get_name("byte_offset"),
      stored_len: row.get_name("stored_len"),
      raw_len: row.get_name("raw_len"),
      codec: row.get_name("codec"),
    }
  }
  found
}

///|
pub async fn create_xet_xorb_session(
  tx : @database.DbTransaction,
  token_hash : String,
  storage_scope : String,
  repository_id : @ids.RepositoryId,
  xorb_oid : String,
  expected_size : Int64,
  storage_location : String,
  staging_key : String,
  actor_id : Int64?,
  expires_at_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO cas_xet_xorb_session (
    #|  token_hash, storage_scope, repository_id, xorb_oid, expected_size,
    #|  storage_location, staging_key, actor_id, expires_at_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
  ignore(
    tx.execute(sql, params=[
      token_hash,
      storage_scope,
      repository_id.0,
      xorb_oid,
      expected_size,
      storage_location,
      staging_key,
      actor_id,
      expires_at_ms,
    ]),
  )
}

///|
pub async fn find_xet_xorb_session_by_hash(
  client : @database.Database,
  token_hash : String,
) -> XetXorbSessionRow? {
  let sql =
    // language = SQL
    #|SELECT id, storage_scope, repository_id, xorb_oid, expected_size,
    #|  storage_location, staging_key, actor_id, expires_at_ms, completed_at_ms
    #|FROM cas_xet_xorb_session
    #|WHERE token_hash = $1
  match client.query_opt(sql, params=[token_hash]) {
    Some(row) =>
      Some({
        id: row.get_name("id"),
        storage_scope: row.get_name("storage_scope"),
        repository_id: @ids.Id::new(row.get_name("repository_id")),
        xorb_oid: row.get_name("xorb_oid"),
        expected_size: row.get_name("expected_size"),
        storage_location: row.get_name("storage_location"),
        staging_key: row.get_name("staging_key"),
        actor_id: row.get_name("actor_id"),
        expires_at_ms: row.get_name("expires_at_ms"),
        completed_at_ms: row.get_name("completed_at_ms"),
      })
    None => None
  }
}

///|
pub async fn complete_xet_xorb_session(
  tx : @database.DbTransaction,
  id : Int64,
  completed_at_ms : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE cas_xet_xorb_session
    #|SET completed_at_ms = $1
    #|WHERE id = $2
    #|  AND completed_at_ms IS NULL
  tx.execute(sql, params=[completed_at_ms, id]) == 1
}

///|
pub async fn upsert_xet_xorb_and_chunks(
  tx : @database.DbTransaction,
  storage_scope : String,
  xorb_oid : String,
  byte_size : Int64,
  raw_bytes : Int64,
  chunk_count : Int32,
  storage_location : String,
  storage_key : String,
  created_at : Int64,
  chunks : Array[XetChunkRow],
) -> Unit {
  let xorb_sql =
    // language = SQL
    #|INSERT INTO cas_xet_xorb (
    #|  storage_scope, xorb_oid, byte_size, raw_bytes, chunk_count,
    #|  storage_location, storage_key, created_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
    #|ON CONFLICT (storage_scope, xorb_oid) DO NOTHING
  ignore(
    tx.execute(xorb_sql, params=[
      storage_scope, xorb_oid, byte_size, raw_bytes, chunk_count, storage_location,
      storage_key, created_at,
    ]),
  )
  let chunk_sql =
    // language = SQL
    #|INSERT INTO cas_xet_chunk (
    #|  storage_scope, chunk_hash, xorb_oid, chunk_index,
    #|  byte_offset, stored_len, raw_len, codec
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
    #|ON CONFLICT (storage_scope, chunk_hash) DO NOTHING
  for ch in chunks {
    ignore(
      tx.execute(chunk_sql, params=[
        storage_scope,
        ch.chunk_hash,
        ch.xorb_oid,
        ch.chunk_index,
        ch.byte_offset,
        ch.stored_len,
        ch.raw_len,
        ch.codec,
      ]),
    )
  }
}

///|
pub async fn upsert_xet_reconstruction(
  tx : @database.DbTransaction,
  storage_scope : String,
  repository_id : @ids.RepositoryId,
  file_oid : String,
  total_size : Int64,
  terms_json : String,
  referenced_xorbs : Array[String],
  actor_id : Int64?,
  now_ms : Int64,
) -> Unit {
  let sentinel_key = "\{storage_scope}/xet_\{file_oid}"
  upsert_cas_and_bind_repo(
    tx, storage_scope, repository_id, file_oid, total_size, "xet", sentinel_key,
    actor_id, now_ms,
  )
  let sql =
    // language = SQL
    #|INSERT INTO cas_xet_reconstruction (
    #|  storage_scope, file_oid, total_size, terms_json, referenced_xorbs, created_at
    #|)
    #|VALUES ($1, $2, $3, $4, $5::text[], $6)
    #|ON CONFLICT (storage_scope, file_oid) DO NOTHING
  ignore(
    tx.execute(sql, params=[
      storage_scope, file_oid, total_size, terms_json, referenced_xorbs, now_ms,
    ]),
  )
}

///|
pub async fn find_xet_reconstruction(
  client : @database.Database,
  storage_scope : String,
  file_oid : String,
) -> XetReconstructionRow? {
  let sql =
    // language = SQL
    #|SELECT storage_scope, file_oid, total_size, terms_json, created_at
    #|FROM cas_xet_reconstruction
    #|WHERE storage_scope = $1
    #|  AND file_oid = $2
  match client.query_opt(sql, params=[storage_scope, file_oid]) {
    Some(row) =>
      Some({
        storage_scope: row.get_name("storage_scope"),
        file_oid: row.get_name("file_oid"),
        total_size: row.get_name("total_size"),
        terms_json: row.get_name("terms_json"),
        created_at: row.get_name("created_at"),
      })
    None => None
  }
}

///|
pub async fn create_xet_download_token(
  tx : @database.DbTransaction,
  token_hash : String,
  repository_id : @ids.RepositoryId,
  storage_scope : String,
  xorb_oid : String,
  expires_at_ms : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO cas_xet_download_token (
    #|  token_hash, repository_id, storage_scope, xorb_oid, expires_at_ms
    #|)
    #|VALUES ($1, $2, $3, $4, $5)
  ignore(
    tx.execute(sql, params=[
      token_hash,
      repository_id.0,
      storage_scope,
      xorb_oid,
      expires_at_ms,
    ]),
  )
}

///|
pub async fn find_xet_download_token(
  client : @database.Database,
  token_hash : String,
) -> XetDownloadTokenRow? {
  let sql =
    // language = SQL
    #|SELECT repository_id, storage_scope, xorb_oid, expires_at_ms
    #|FROM cas_xet_download_token
    #|WHERE token_hash = $1
  match client.query_opt(sql, params=[token_hash]) {
    Some(row) =>
      Some({
        repository_id: @ids.Id::new(row.get_name("repository_id")),
        storage_scope: row.get_name("storage_scope"),
        xorb_oid: row.get_name("xorb_oid"),
        expires_at_ms: row.get_name("expires_at_ms"),
      })
    None => None
  }
}

///|
pub async fn sweep_xet_gc(
  tx : @database.DbTransaction,
  now_ms : Int64,
  grace_ms : Int64,
  cleanup_delay_ms : Int64,
  limit : Int32,
) -> (Int32, Int32) {
  let del_tok_sql =
    // language = SQL
    #|DELETE FROM cas_xet_download_token
    #|WHERE expires_at_ms <= $1
  ignore(tx.execute(del_tok_sql, params=[now_ms]))
  let exp_sess_sql =
    // language = SQL
    #|WITH expired AS (
    #|  SELECT id, storage_scope, xorb_oid, storage_location, staging_key
    #|  FROM cas_xet_xorb_session
    #|  WHERE completed_at_ms IS NULL
    #|    AND expires_at_ms <= $1
    #|  ORDER BY id
    #|  LIMIT $2
    #|  FOR UPDATE SKIP LOCKED
    #|), deleted AS (
    #|  DELETE FROM cas_xet_xorb_session s
    #|  USING expired e
    #|  WHERE s.id = e.id
    #|  RETURNING e.storage_scope, e.xorb_oid, e.storage_location, e.staging_key
    #|), enqueued AS (
    #|  INSERT INTO cas_cleanup_intent (storage_location, storage_key, remove_after_ms, created_at)
    #|  SELECT d.storage_location, d.staging_key, $1, $1
    #|  FROM deleted d
    #|  WHERE NOT EXISTS (
    #|    SELECT 1 FROM cas_xet_xorb x
    #|    WHERE x.storage_scope = d.storage_scope
    #|      AND x.xorb_oid = d.xorb_oid
    #|      AND x.storage_key = d.staging_key
    #|  )
    #|)
    #|SELECT COUNT(*) AS swept FROM deleted
  let expired = (
    tx
    .query_one(exp_sess_sql, params=[now_ms, limit.to_int64()])
    .get_name("swept") : Int64).to_int()
  let cutoff = now_ms - grace_ms
  let remove_after = now_ms + cleanup_delay_ms
  let sweep_xorbs_sql =
    // language = SQL
    #|WITH candidates AS (
    #|  SELECT x.storage_scope, x.xorb_oid, x.storage_location, x.storage_key
    #|  FROM cas_xet_xorb x
    #|  WHERE x.created_at <= $1
    #|    AND NOT EXISTS (
    #|      SELECT 1 FROM cas_xet_reconstruction r
    #|      WHERE r.storage_scope = x.storage_scope
    #|        AND x.xorb_oid = ANY(r.referenced_xorbs)
    #|    )
    #|    AND NOT EXISTS (
    #|      SELECT 1 FROM cas_xet_xorb_session s
    #|      WHERE s.storage_scope = x.storage_scope
    #|        AND s.xorb_oid = x.xorb_oid
    #|        AND s.completed_at_ms IS NULL
    #|        AND s.expires_at_ms > $2
    #|    )
    #|  ORDER BY x.created_at
    #|  LIMIT $3
    #|  FOR UPDATE OF x SKIP LOCKED
    #|), removed AS (
    #|  DELETE FROM cas_xet_xorb x
    #|  USING candidates c
    #|  WHERE x.storage_scope = c.storage_scope
    #|    AND x.xorb_oid = c.xorb_oid
    #|  RETURNING c.storage_location, c.storage_key
    #|), enqueued AS (
    #|  INSERT INTO cas_cleanup_intent (storage_location, storage_key, remove_after_ms, created_at)
    #|  SELECT r.storage_location, r.storage_key, $4, $2
    #|  FROM removed r
    #|)
    #|SELECT COUNT(*) AS swept FROM removed
  let swept = (
    tx
    .query_one(sweep_xorbs_sql, params=[
      cutoff,
      now_ms,
      limit.to_int64(),
      remove_after,
    ])
    .get_name("swept") : Int64).to_int()
  (expired, swept)
}
