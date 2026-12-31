///|
/// Default threshold above which `moonhub-xet` custom transfer is negotiated
/// when a client advertises both `moonhub-xet` and `basic` (1 MiB).
pub let default_xet_threshold_bytes : Int64 = 1048576L

///|
/// Maximum serialized Xorb size (64 MiB uncompressed + MXB1 header overhead).
pub let max_xorb_wire_bytes : Int64 = 83886080L

///|
pub let max_dedup_chunks : Int32 = 4096

///|
pub let max_shard_chunks : Int32 = 262144

///|
#derive(Eq, Debug)
pub(all) struct XorbUploadPlan {
  xorb_oid : String
  size : Int64
  already_present : Bool
  session_token : String?
  presigned_put : @storage.PresignedRequest?
  expires_in : Int32
}

///|
#derive(Eq, Debug)
pub(all) struct XorbMeta {
  xorb_oid : String
  byte_size : Int64
  raw_bytes : Int64
  chunk_count : Int32
}

///|
#derive(Eq, Debug)
pub(all) struct XorbDownloadTarget {
  xorb_oid : String
  byte_size : Int64
  presigned_get : @storage.PresignedRequest?
  download_token : String?
  expires_in : Int32
}

///|
#derive(Eq, Debug)
pub(all) struct XetReconstructionPlan {
  file_oid : String
  total_size : Int64
  terms : Array[@xet.ReconstructionTerm]
  xorbs : Map[String, XorbDownloadTarget]
}

///|
fn xorb_storage_key(storage_scope : String, xorb_oid : String) -> String {
  "\{storage_scope}/xorb_\{xorb_oid}"
}

///|
/// Scope-isolated chunk deduplication query (RFC 0008 §3.3). Never checks
/// chunks outside `repo_<repository_id>` so private repositories cannot leak
/// file or chunk existence across repository boundaries.
pub async fn Service::xet_dedup(
  self : Service,
  scope : @repository.RepositoryScope,
  chunk_hashes : Array[String],
) -> Array[@xet.ChunkLocation] {
  guard chunk_hashes.length() <= max_dedup_chunks else {
    raise @domain.BadRequest(message="dedup query exceeds 4096 chunk limit")
  }
  let unique : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  for h in chunk_hashes {
    guard @xet.valid_sha256_hex(h) else {
      raise @domain.BadRequest(message="invalid SHA-256 chunk hash")
    }
    if !seen.contains(h) {
      seen[h] = true
      unique.push(h)
    }
  }
  if unique.is_empty() {
    return []
  }
  let found = @queries.find_xet_chunks(
    self.pool,
    repo_storage_scope(scope.id),
    unique,
  )
  let out : Array[@xet.ChunkLocation] = []
  for _, row in found {
    let codec = @xet.ChunkCodec::from_name(row.codec) catch {
      _ => raise @domain.BadRequest(message="corrupt stored chunk codec")
    }
    out.push({
      chunk_hash: row.chunk_hash,
      xorb_oid: row.xorb_oid,
      chunk_index: row.chunk_index,
      byte_offset: row.byte_offset,
      stored_len: row.stored_len,
      raw_len: row.raw_len,
      codec,
    })
  }
  out
}

///|
/// Plan an upload for a new immutable Xorb container inside this repository's
/// isolated CAS scope.
pub async fn Service::xet_plan_xorb_upload(
  self : Service,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser?,
  xorb_oid : String,
  byte_size : Int64,
  expires_in~ : Int32 = 900,
) -> XorbUploadPlan {
  guard @xet.valid_sha256_hex(xorb_oid) &&
    byte_size > 0L &&
    byte_size <= max_xorb_wire_bytes else {
    raise @domain.BadRequest(message="invalid Xorb oid or byte size")
  }
  let storage_scope = repo_storage_scope(scope.id)
  if @queries.find_xet_xorb(self.pool, storage_scope, xorb_oid)
    is Some(existing) {
    guard existing.byte_size == byte_size else {
      raise @domain.BadRequest(
        message="Xorb size mismatch for existing xorb_oid",
      )
    }
    return {
      xorb_oid,
      size: byte_size,
      already_present: true,
      session_token: None,
      presigned_put: None,
      expires_in,
    }
  }
  let location = self.destination()
  let store = self.store(location)
  let staging_key = xorb_storage_key(storage_scope, xorb_oid)
  let session_token = "mhxorb_" + @identity.random_hex(32)
  let token_hash = @identity.hash_token(session_token)
  let now = (self.clock)()
  let ttl = if expires_in < 60 {
    60
  } else if expires_in > 3600 {
    3600
  } else {
    expires_in
  }
  let expires_at = now + ttl.to_int64() * 1000L
  let presigned_put = if store.is_s3() {
    store.presign_put(staging_key, byte_size, xorb_oid, expires_in=ttl)
  } else {
    None
  }
  self.pool.with_transaction(tx => {
    @queries.create_xet_xorb_session(
      tx,
      token_hash,
      storage_scope,
      scope.id,
      xorb_oid,
      byte_size,
      location,
      staging_key,
      actor.map(u => u.id.0),
      expires_at,
    )
  })
  {
    xorb_oid,
    size: byte_size,
    already_present: false,
    session_token: Some(session_token),
    presigned_put,
    expires_in: ttl,
  }
}

///|
async fn Service::commit_verified_xorb_entries(
  self : Service,
  session : @queries.XetXorbSessionRow,
  entries : Array[@xet.XorbChunkEntry],
) -> XorbMeta {
  let mut raw_total = 0L
  let rows : Array[@queries.XetChunkRow] = []
  for e in entries {
    raw_total += e.raw_len.to_int64()
    rows.push({
      chunk_hash: e.chunk_hash,
      xorb_oid: session.xorb_oid,
      chunk_index: e.chunk_index,
      byte_offset: e.byte_offset,
      stored_len: e.stored_len,
      raw_len: e.raw_len,
      codec: e.codec.to_name(),
    })
  }
  let now = (self.clock)()
  self.pool.with_transaction(tx => {
    ignore(@queries.complete_xet_xorb_session(tx, session.id, now))
    @queries.upsert_xet_xorb_and_chunks(
      tx,
      session.storage_scope,
      session.xorb_oid,
      session.expected_size,
      raw_total,
      entries.length(),
      session.storage_location,
      session.staging_key,
      now,
      rows,
    )
  })
  {
    xorb_oid: session.xorb_oid,
    byte_size: session.expected_size,
    raw_bytes: raw_total,
    chunk_count: entries.length(),
  }
}

///|
/// Accept a streamed Xorb upload on local FS, verify the overall Xorb SHA-256,
/// MXB1 header, and every chunk's SHA-256, persist atomically, and index chunks.
pub async fn Service::xet_upload_xorb_stream(
  self : Service,
  token : String,
  next : async () -> Bytes?,
) -> XorbMeta {
  guard token.has_prefix("mhxorb_") && token.length() == 71 else {
    raise @domain.Unauthorized(message="invalid Xorb upload token")
  }
  let now = (self.clock)()
  guard @queries.find_xet_xorb_session_by_hash(
      self.pool,
      @identity.hash_token(token),
    )
    is Some(session) else {
    raise @domain.Unauthorized(message="invalid or expired Xorb upload token")
  }
  guard session.completed_at_ms is None && session.expires_at_ms > now else {
    raise @domain.Unauthorized(message="Xorb upload session expired or used")
  }
  let expected = session.expected_size.to_int()
  let buf = Buffer(capacity=expected)
  while next() is Some(chunk) {
    guard buf.length() + chunk.length() <= expected else {
      raise @domain.BadRequest(message="Xorb upload exceeds expected byte size")
    }
    buf.write_bytesview(chunk)
  }
  let data = buf.to_bytes()
  guard data.length() == expected else {
    raise @domain.BadRequest(message="Xorb upload truncated")
  }
  let entries = @xet.verify_xorb(session.xorb_oid, data[:]) catch {
    _ =>
      raise @domain.BadRequest(message="invalid Xorb payload or chunk digest")
  }
  let store = self.store(session.storage_location)
  let sent = Ref(false)
  ignore(
    store.put_stream(
      session.staging_key,
      session.expected_size,
      session.xorb_oid,
      () => {
        if !sent.val {
          sent.val = true
          Some(data)
        } else {
          None
        }
      },
    ) catch {
      _ => raise @domain.BadRequest(message="failed to store verified Xorb")
    },
  )
  self.commit_verified_xorb_entries(session, entries)
}

///|
/// Verify an out-of-band (e.g. S3 presigned PUT) Xorb upload by session token.
pub async fn Service::xet_verify_xorb_by_session(
  self : Service,
  repo : @domain.RepoId,
  xorb_oid : String,
  byte_size : Int64,
  token : String,
) -> XorbMeta {
  guard token.has_prefix("mhxorb_") && token.length() == 71 else {
    raise @domain.Unauthorized(message="invalid Xorb verify token")
  }
  let now = (self.clock)()
  guard @queries.find_xet_xorb_session_by_hash(
      self.pool,
      @identity.hash_token(token),
    )
    is Some(session) else {
    raise @domain.Unauthorized(message="invalid Xorb upload session")
  }
  guard @queries.find_repository_scope(self.pool, repo.owner, repo.name)
    is Some((repo_id, _)) &&
    repo_id == session.repository_id &&
    session.xorb_oid == xorb_oid &&
    session.expected_size == byte_size else {
    raise @domain.Unauthorized(message="Xorb verify session mismatch")
  }
  if session.completed_at_ms is Some(_) {
    guard @queries.find_xet_xorb(self.pool, session.storage_scope, xorb_oid)
      is Some(existing) else {
      raise @domain.NotFound(message="verified Xorb not found")
    }
    return {
      xorb_oid: existing.xorb_oid,
      byte_size: existing.byte_size,
      raw_bytes: existing.raw_bytes,
      chunk_count: existing.chunk_count,
    }
  }
  guard session.expires_at_ms > now else {
    raise @domain.Unauthorized(message="Xorb upload session expired")
  }
  let store = self.store(session.storage_location)
  let buf = Buffer(capacity=session.expected_size.to_int())
  store.with_reader(session.staging_key, session.expected_size, reader => {
    while reader.read() is Some(chunk) {
      buf.write_bytesview(chunk)
    }
  }) catch {
    _ => raise @domain.BadRequest(message="uploaded Xorb missing or wrong size")
  }
  let data = buf.to_bytes()
  let entries = @xet.verify_xorb(session.xorb_oid, data[:]) catch {
    _ => {
      self.pool.with_transaction(tx => {
        @queries.enqueue_cleanup_intent(
          tx,
          session.storage_location,
          session.staging_key,
          now,
          now,
        )
      })
      raise @domain.BadRequest(
        message="uploaded Xorb failed SHA-256 or chunk verification",
      )
    }
  }
  self.commit_verified_xorb_entries(session, entries)
}

///|
/// Commit a file reconstruction Shard referencing already-verified chunks in
/// this repository's isolated CAS scope, and bind `(repository_id, file_oid)`.
pub async fn Service::xet_commit_shard(
  self : Service,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser?,
  file_oid : String,
  total_size : Int64,
  chunk_hashes : Array[String],
) -> Array[@xet.ReconstructionTerm] {
  self.validate_spec({ oid: file_oid, size: total_size, })
  guard chunk_hashes.length() <= max_shard_chunks else {
    raise @domain.BadRequest(message="shard exceeds maximum chunk count")
  }
  let storage_scope = repo_storage_scope(scope.id)
  if @queries.find_repo_lfs_object(self.pool, scope.id, file_oid) is Some(bound) {
    guard bound.size == total_size else {
      raise @domain.BadRequest(message="existing file size mismatch")
    }
    if @queries.find_xet_reconstruction(self.pool, storage_scope, file_oid)
      is Some(existing) {
      return parse_reconstruction_terms_json(existing.terms_json)
    }
    return []
  }
  let used = @queries.repo_lfs_total_bytes(self.pool, scope.id)
  guard total_size <= self.repo_quota_bytes - used else {
    raise @domain.Forbidden(message="repository LFS storage quota exceeded")
  }
  if total_size == 0L {
    guard chunk_hashes.is_empty() &&
      file_oid ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" else {
      raise @domain.BadRequest(message="invalid empty file shard")
    }
    let now = (self.clock)()
    self.pool.with_transaction(tx => {
      @queries.upsert_xet_reconstruction(
        tx,
        storage_scope,
        scope.id,
        file_oid,
        0L,
        "[]",
        [],
        actor.map(u => u.id.0),
        now,
      )
    })
    return []
  }
  guard !chunk_hashes.is_empty() else {
    raise @domain.BadRequest(message="non-empty file shard requires chunks")
  }
  // Resolve unique chunk hashes in bounded batches of 4096.
  let lookup : Map[String, @queries.XetChunkRow] = Map([])
  let unique : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  for h in chunk_hashes {
    guard @xet.valid_sha256_hex(h) else {
      raise @domain.BadRequest(message="invalid chunk hash in shard")
    }
    if !seen.contains(h) {
      seen[h] = true
      unique.push(h)
    }
  }
  let mut idx = 0
  while idx < unique.length() {
    let end = Int32::min(idx + max_dedup_chunks, unique.length())
    let slice : Array[String] = []
    for i = idx; i < end; i = i + 1 {
      slice.push(unique[i])
    }
    let batch = @queries.find_xet_chunks(self.pool, storage_scope, slice)
    for k, v in batch {
      lookup[k] = v
    }
    idx = end
  }
  let locations : Array[@xet.ChunkLocation] = []
  let mut sum_bytes = 0L
  let xorb_seen : Map[String, Bool] = Map([])
  let referenced_xorbs : Array[String] = []
  for h in chunk_hashes {
    guard lookup.get(h) is Some(row) else {
      raise @domain.BadRequest(
        message="shard references uncommitted chunk: \{h}",
      )
    }
    let codec = @xet.ChunkCodec::from_name(row.codec) catch {
      _ => raise @domain.BadRequest(message="corrupt stored chunk codec")
    }
    sum_bytes += row.raw_len.to_int64()
    if !xorb_seen.contains(row.xorb_oid) {
      xorb_seen[row.xorb_oid] = true
      referenced_xorbs.push(row.xorb_oid)
    }
    locations.push({
      chunk_hash: row.chunk_hash,
      xorb_oid: row.xorb_oid,
      chunk_index: row.chunk_index,
      byte_offset: row.byte_offset,
      stored_len: row.stored_len,
      raw_len: row.raw_len,
      codec,
    })
  }
  guard sum_bytes == total_size else {
    raise @domain.BadRequest(
      message="shard chunk lengths (\{sum_bytes}) do not match total_size (\{total_size})",
    )
  }
  let terms = @xet.coalesce_reconstruction_terms(locations)
  let terms_json = Json::array(terms.map(t => t.to_json_value())).stringify()
  let now = (self.clock)()
  self.pool.with_transaction(tx => {
    @queries.upsert_xet_reconstruction(
      tx,
      storage_scope,
      scope.id,
      file_oid,
      total_size,
      terms_json,
      referenced_xorbs,
      actor.map(u => u.id.0),
      now,
    )
  })
  terms
}

///|
fn parse_reconstruction_terms_json(
  raw : String,
) -> Array[@xet.ReconstructionTerm] raise {
  let parsed = @json.parse(raw) catch {
    _ => raise @domain.BadRequest(message="corrupt reconstruction terms JSON")
  }
  guard parsed is Array(items) else {
    raise @domain.BadRequest(message="corrupt reconstruction terms array")
  }
  let out : Array[@xet.ReconstructionTerm] = []
  for item in items {
    let term = @xet.ReconstructionTerm::from_json_value(item) catch {
      _ => raise @domain.BadRequest(message="corrupt reconstruction term item")
    }
    out.push(term)
  }
  out
}

///|
/// Return whether a repository-bound object has a Xet chunk reconstruction.
pub async fn Service::xet_has_reconstruction(
  self : Service,
  scope : @repository.RepositoryScope,
  file_oid : String,
) -> Bool {
  guard valid_oid(file_oid) else { return false }
  @queries.find_repo_lfs_object(self.pool, scope.id, file_oid) is Some(row) &&
  row.storage_location == "xet"
}

///|
/// Build a Xet download reconstruction plan with coalesced Xorb Range terms and
/// per-Xorb presigned S3 URLs or short-lived local Range download tokens.
pub async fn Service::xet_get_reconstruction(
  self : Service,
  scope : @repository.RepositoryScope,
  file_oid : String,
  expires_in~ : Int32 = 900,
) -> XetReconstructionPlan? {
  guard valid_oid(file_oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 file_oid")
  }
  guard @queries.find_repo_lfs_object(self.pool, scope.id, file_oid) is Some(_) else {
    return None
  }
  let storage_scope = repo_storage_scope(scope.id)
  guard @queries.find_xet_reconstruction(self.pool, storage_scope, file_oid)
    is Some(rec) else {
    return None
  }
  let terms = parse_reconstruction_terms_json(rec.terms_json)
  let xorb_ids : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  for term in terms {
    if !seen.contains(term.xorb_oid) {
      seen[term.xorb_oid] = true
      xorb_ids.push(term.xorb_oid)
    }
  }
  let xorb_rows = @queries.find_xet_xorbs(self.pool, storage_scope, xorb_ids)
  let ttl = if expires_in < 60 {
    60
  } else if expires_in > 3600 {
    3600
  } else {
    expires_in
  }
  let now = (self.clock)()
  let expires_at = now + ttl.to_int64() * 1000L
  let targets : Map[String, XorbDownloadTarget] = Map([])
  let pending_tokens : Array[(String, String)] = []
  for xid in xorb_ids {
    guard xorb_rows.get(xid) is Some(xrow) else {
      raise @domain.NotFound(message="referenced Xorb is missing: \{xid}")
    }
    let store = self.store(xrow.storage_location)
    if store.is_s3() {
      let pre = store.presign_get(xrow.storage_key, expires_in=ttl)
      targets[xid] = {
        xorb_oid: xid,
        byte_size: xrow.byte_size,
        presigned_get: pre,
        download_token: None,
        expires_in: ttl,
      }
    } else {
      let tok = "mhxget_" + @identity.random_hex(32)
      pending_tokens.push((@identity.hash_token(tok), xid))
      targets[xid] = {
        xorb_oid: xid,
        byte_size: xrow.byte_size,
        presigned_get: None,
        download_token: Some(tok),
        expires_in: ttl,
      }
    }
  }
  if !pending_tokens.is_empty() {
    self.pool.with_transaction(tx => {
      for pair in pending_tokens {
        @queries.create_xet_download_token(
          tx,
          pair.0,
          scope.id,
          storage_scope,
          pair.1,
          expires_at,
        )
      }
    })
  }
  Some({
    file_oid: rec.file_oid,
    total_size: rec.total_size,
    terms,
    xorbs: targets,
  })
}

///|
/// Read an exact byte range from a Xorb using a scoped `mhxget_` download token.
/// Returns `(total_xorb_size, slice_bytes)`.
pub async fn Service::xet_read_xorb_range(
  self : Service,
  token : String,
  range : (Int64, Int64)?,
) -> (Int64, Int64, Bytes) {
  guard token.has_prefix("mhxget_") && token.length() == 71 else {
    raise @domain.Unauthorized(message="invalid Xorb download token")
  }
  let now = (self.clock)()
  guard @queries.find_xet_download_token(self.pool, @identity.hash_token(token))
    is Some(grant) &&
    grant.expires_at_ms > now else {
    raise @domain.Unauthorized(message="invalid or expired Xorb download token")
  }
  guard @queries.find_xet_xorb(self.pool, grant.storage_scope, grant.xorb_oid)
    is Some(xorb) else {
    raise @domain.NotFound(message="Xorb not found")
  }
  let (start, end) = match range {
    Some((s, e)) => {
      guard s >= 0L && e >= s && e < xorb.byte_size else {
        raise @domain.BadRequest(message="invalid Xorb byte range")
      }
      (s, e)
    }
    None => (0L, xorb.byte_size - 1L)
  }
  let length = (end - start + 1L).to_int()
  let store = self.store(xorb.storage_location)
  let bytes = store.read_range(xorb.storage_key, start, length) catch {
    _ => raise @domain.NotFound(message="failed to read Xorb range")
  }
  (xorb.byte_size, start, bytes)
}

///|
/// Stream a Xet-stored file as verified raw bytes (used automatically by legacy
/// `basic` Git LFS downloads AND CI `actions/checkout` `lfs: true`).
async fn Service::xet_with_object_reader(
  self : Service,
  storage_scope : String,
  file_oid : String,
  expected_size : Int64,
  consume : async (Int64, @storage.Reader) -> Unit,
) -> Bool {
  guard @queries.find_xet_reconstruction(self.pool, storage_scope, file_oid)
    is Some(rec) else {
    return false
  }
  let terms = parse_reconstruction_terms_json(rec.terms_json)
  let xorb_ids : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  for term in terms {
    if !seen.contains(term.xorb_oid) {
      seen[term.xorb_oid] = true
      xorb_ids.push(term.xorb_oid)
    }
  }
  let xorbs = @queries.find_xet_xorbs(self.pool, storage_scope, xorb_ids)
  let term_idx = Ref(0)
  let chunk_idx = Ref(0)
  let current_range : Ref[Bytes?] = Ref(None)
  let hasher = @xet.Sha256Hasher::new()
  let emitted = Ref(0L)
  let reader = @storage.Reader::from_fn(async fn() {
    while term_idx.val < terms.length() {
      let term = terms[term_idx.val]
      let range_bytes = match current_range.val {
        Some(b) => b
        None => {
          guard xorbs.get(term.xorb_oid) is Some(xrow) else {
            raise @domain.NotFound(message="missing Xorb during reconstruction")
          }
          let store = self.store(xrow.storage_location)
          let fetched = store.read_range(
            xrow.storage_key,
            term.byte_offset.to_int64(),
            term.byte_length,
          ) catch {
            _ => raise @domain.BadRequest(message="failed reading Xorb range")
          }
          current_range.val = Some(fetched)
          fetched
        }
      }
      if chunk_idx.val < term.chunks.length() {
        let ch = term.chunks[chunk_idx.val]
        chunk_idx.val += 1
        let slice = range_bytes[ch.offset_in_range:ch.offset_in_range +
          ch.stored_len]
        let raw = @xet.decode_verified_chunk(
          slice,
          ch.codec,
          ch.raw_len,
          ch.chunk_hash,
        ) catch {
          _ =>
            raise @domain.BadRequest(
              message="corrupt chunk during basic fallback reconstruction",
            )
        }
        hasher.update(raw[:])
        emitted.val += raw.length().to_int64()
        return Some(raw)
      }
      term_idx.val += 1
      chunk_idx.val = 0
      current_range.val = None
    }
    guard emitted.val == expected_size && hasher.finalize_hex() == file_oid else {
      raise @domain.BadRequest(
        message="reconstructed file failed SHA-256 verification",
      )
    }
    None
  })
  consume(expected_size, reader)
  true
}
