///|
pub struct Service {
  pool : @database.Database
  root : String
  storage : @storage.Config?
  max_object_bytes : Int64
  repo_quota_bytes : Int64
  session_ttl_ms : Int64
  clock : () -> Int64
}

///|
pub fn Service::new(
  pool : @database.Database,
  root : String,
  storage? : @storage.Config,
  max_object_bytes~ : Int64 = default_max_object_bytes,
  repo_quota_bytes~ : Int64 = default_repo_quota_bytes,
  session_ttl_ms~ : Int64 = default_session_ttl_ms,
  clock~ : () -> Int64 = @async.now,
) -> Service {
  {
    pool,
    root,
    storage,
    max_object_bytes,
    repo_quota_bytes,
    session_ttl_ms,
    clock,
  }
}

///|
fn Service::store(self : Service, location : String) -> @storage.Store raise {
  let legacy_root = self.root + "/.cas-objects"
  if self.storage is Some(config) {
    config.resolve(location, legacy_root~)
  } else {
    @storage.resolve(location, legacy_root~)
  }
}

///|
fn Service::destination(self : Service) -> String {
  self.storage.map_or("legacy-fs", config => config.cas)
}

///|
fn storage_key_for(storage_scope : String, oid : String) -> String {
  storage_scope + "/" + oid
}

///|
fn Service::validate_spec(self : Service, spec : ObjectSpec) -> Unit raise {
  guard valid_oid(spec.oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  guard spec.size >= 0L && spec.size <= self.max_object_bytes else {
    raise @domain.BadRequest(message="CAS object size exceeds allowed limit")
  }
}

///|
/// Plan an upload for a single object inside the repository's isolated CAS
/// scope. If the object is already committed in this scope, binds it to the
/// repository and returns `already_present: true` so clients skip uploading.
pub async fn Service::plan_upload(
  self : Service,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser?,
  spec : ObjectSpec,
) -> UploadPlan {
  self.validate_spec(spec)
  let storage_scope = repo_storage_scope(scope.id)
  let now = (self.clock)()
  let actor_id = actor.map(u => u.id.0)
  let expires_in = (self.session_ttl_ms / 1000L).to_int()
  if @queries.find_cas_object(self.pool, storage_scope, spec.oid)
    is Some(existing) {
    guard existing.size == spec.size else {
      raise @domain.BadRequest(
        message="object size does not match stored CAS digest",
      )
    }
    self.pool.with_transaction(tx => {
      @queries.bind_repo_lfs_object(
        tx,
        scope.id,
        spec.oid,
        storage_scope,
        spec.size,
        actor_id,
        now,
      )
    })
    return {
      oid: spec.oid,
      size: spec.size,
      already_present: true,
      session_token: None,
      presigned_put: None,
      expires_in,
    }
  }
  let used = @queries.repo_lfs_total_bytes(self.pool, scope.id)
  guard spec.size <= self.repo_quota_bytes - used else {
    raise @domain.BadRequest(message="repository LFS storage quota exceeded")
  }
  let location = self.destination()
  let store = self.store(location)
  let staging_key = storage_key_for(storage_scope, spec.oid)
  let presigned_put = if store.is_s3() {
    store.presign_put(staging_key, spec.size, spec.oid, expires_in~)
  } else {
    None
  }
  let token = @identity.random_hex(32)
  let token_hash = @identity.hash_token(token)
  let expires_at = now + self.session_ttl_ms
  ignore(
    self.pool.with_transaction(tx => {
      @queries.create_upload_session(
        tx,
        token_hash,
        storage_scope,
        scope.id,
        spec.oid,
        spec.size,
        location,
        staging_key,
        actor_id,
        expires_at,
      )
    }),
  )
  {
    oid: spec.oid,
    size: spec.size,
    already_present: false,
    session_token: Some(token),
    presigned_put,
    expires_in,
  }
}

///|
/// Stream an uploaded object body authorized by a one-time upload session token,
/// verify its exact size and SHA-256 digest before publication, and atomically
/// commit `cas_object` + `repo_lfs_object`.
pub async fn Service::upload_stream(
  self : Service,
  token : String,
  next : async () -> Bytes?,
) -> ObjectSpec {
  guard !token.is_empty() && token.length() <= 128 else {
    raise @domain.Unauthorized(message="invalid CAS upload token")
  }
  let token_hash = @identity.hash_token(token)
  guard @queries.find_upload_session_by_hash(self.pool, token_hash)
    is Some(session) else {
    raise @domain.Unauthorized(message="unknown CAS upload session")
  }
  let now = (self.clock)()
  guard session.completed_at_ms is None else {
    raise @domain.BadRequest(message="CAS upload session already completed")
  }
  guard session.expires_at_ms > now else {
    raise @domain.Unauthorized(message="CAS upload session expired")
  }
  let store = self.store(session.storage_location)
  let info = store.put_stream(
    session.staging_key,
    session.expected_size,
    session.oid,
    next,
  ) catch {
    @storage.IntegrityFailure =>
      raise @domain.BadRequest(
        message="uploaded object size or SHA-256 digest does not match",
      )
    err => raise err
  }
  guard info.size == session.expected_size &&
    info.digest == "sha256:" + session.oid else {
    raise @domain.BadRequest(message="uploaded object integrity mismatch")
  }
  let committed_at = (self.clock)()
  self.pool.with_transaction(tx => {
    guard @queries.complete_upload_session(tx, session.id, committed_at) else {
      raise @domain.BadRequest(message="CAS upload session already completed")
    }
    match (session.repository_id, session.organization_id, session.service) {
      (Some(repo_id), _, _) =>
        @queries.upsert_cas_and_bind_repo(
          tx,
          session.storage_scope,
          repo_id,
          session.oid,
          session.expected_size,
          session.storage_location,
          session.staging_key,
          session.actor_id,
          committed_at,
        )
      (None, Some(org_id), Some(service)) =>
        @queries.upsert_cas_and_bind_org(
          tx,
          session.storage_scope,
          org_id,
          service,
          session.oid,
          session.expected_size,
          session.storage_location,
          session.staging_key,
          session.actor_id,
          committed_at,
        )
      _ =>
        raise @domain.BadRequest(
          message="CAS upload session has invalid owner metadata",
        )
    }
  })
  { oid: session.oid, size: session.expected_size, }
}

///|
/// Verify and finalize an uploaded object (used both by Git LFS `actions.verify`
/// and after S3 presigned PUT completion). Rejects missing, wrong-size, or
/// corrupted objects without publishing a `committed` CAS record.
pub async fn Service::verify_upload(
  self : Service,
  scope : @repository.RepositoryScope,
  spec : ObjectSpec,
  token? : String,
) -> Unit {
  self.validate_spec(spec)
  if @queries.find_repo_lfs_object(self.pool, scope.id, spec.oid) is Some(bound) {
    guard bound.size == spec.size else {
      raise @domain.BadRequest(message="verified object size mismatch")
    }
    return
  }
  let storage_scope = repo_storage_scope(scope.id)
  let now = (self.clock)()
  let session = match token {
    Some(raw) => {
      guard !raw.is_empty() && raw.length() <= 128 else {
        raise @domain.Unauthorized(message="invalid CAS verify token")
      }
      @queries.find_upload_session_by_hash(self.pool, @identity.hash_token(raw))
    }
    None =>
      @queries.find_latest_open_session(
        self.pool,
        scope.id,
        storage_scope,
        spec.oid,
        now,
      )
  }
  guard session is Some(session) &&
    session.repository_id == Some(scope.id) &&
    session.storage_scope == storage_scope &&
    session.oid == spec.oid &&
    session.expected_size == spec.size else {
    raise @domain.NotFound(message="matching CAS upload session not found")
  }
  if session.completed_at_ms is Some(_) {
    guard @queries.find_repo_lfs_object(self.pool, scope.id, spec.oid)
      is Some(_) else {
      raise @domain.NotFound(message="verified CAS object not found")
    }
    return
  }
  guard session.expires_at_ms > now else {
    raise @domain.Unauthorized(message="CAS upload session expired")
  }
  let store = self.store(session.storage_location)
  let valid = store.verify_digest(
    session.staging_key,
    session.expected_size,
    session.oid,
  )
  guard valid else {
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
      message="uploaded object failed SHA-256 or size verification",
    )
  }
  let committed_at = (self.clock)()
  self.pool.with_transaction(tx => {
    ignore(@queries.complete_upload_session(tx, session.id, committed_at))
    @queries.upsert_cas_and_bind_repo(
      tx,
      session.storage_scope,
      scope.id,
      session.oid,
      session.expected_size,
      session.storage_location,
      session.staging_key,
      session.actor_id,
      committed_at,
    )
  })
}

///|
/// Plan a download for a single object bound to this repository.
/// Never resolves objects belonging only to another repository.
pub async fn Service::plan_download(
  self : Service,
  scope : @repository.RepositoryScope,
  oid : String,
  expires_in~ : Int32 = 900,
) -> DownloadPlan? {
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  guard @queries.find_repo_lfs_object(self.pool, scope.id, oid) is Some(row) else {
    return None
  }
  let presigned_get = if row.storage_location == "xet" {
    None
  } else {
    let store = self.store(row.storage_location)
    if store.is_s3() {
      store.presign_get(row.storage_key, expires_in~)
    } else {
      None
    }
  }
  Some({
    oid: row.oid,
    size: row.size,
    storage_location: row.storage_location,
    storage_key: row.storage_key,
    presigned_get,
  })
}

///|
/// Stream a repository-bound CAS object by OID. Used by both Git LFS HTTP
/// download endpoints and CI `actions/checkout` (`lfs: true`).
pub async fn Service::with_object_reader(
  self : Service,
  repository_id : @ids.RepositoryId,
  oid : String,
  consume : async (Int64, @storage.Reader) -> Unit,
) -> Bool {
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  guard @queries.find_repo_lfs_object(self.pool, repository_id, oid)
    is Some(row) else {
    return false
  }
  if row.storage_location == "xet" {
    return self.xet_with_object_reader(
      row.storage_scope,
      row.oid,
      row.size,
      consume,
    )
  }
  let store = self.store(row.storage_location)
  store.with_reader(row.storage_key, row.size, reader => {
    consume(row.size, reader)
  })
  true
}

///|
/// Return the subset of `oids` that are NOT yet committed in the repository's
/// isolated CAS scope (for incremental Manifest/Pages/environment uploads).
pub async fn Service::missing_oids(
  self : Service,
  scope : @repository.RepositoryScope,
  oids : Array[String],
) -> Array[String] {
  guard oids.length() <= max_missing_oids else {
    raise @domain.BadRequest(message="too many object IDs in missing check")
  }
  let unique : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  for oid in oids {
    guard valid_oid(oid) else {
      raise @domain.BadRequest(message="invalid SHA-256 object ID")
    }
    if !seen.contains(oid) {
      seen[oid] = true
      unique.push(oid)
    }
  }
  if unique.is_empty() {
    return []
  }
  let existing = @queries.find_existing_cas_oids(
    self.pool,
    repo_storage_scope(scope.id),
    unique,
  )
  unique.filter(oid => !existing.contains(oid))
}

///|
/// Persist an immutable directory manifest whose entries all reference already
/// committed CAS objects in this repository's isolated scope.
pub async fn Service::put_manifest(
  self : Service,
  scope : @repository.RepositoryScope,
  entries : Array[ManifestEntry],
) -> StoredManifest {
  guard entries.length() <= max_missing_oids else {
    raise @domain.BadRequest(message="manifest exceeds maximum entry count")
  }
  let sorted = entries.copy()
  sorted.sort_by((a, b) => a.path.compare(b.path))
  let oids : Array[String] = []
  let seen_paths : Map[String, Bool] = Map([])
  let mut total_bytes = 0L
  for entry in sorted {
    guard valid_manifest_path(entry.path) else {
      raise @domain.BadRequest(message="invalid manifest path: \{entry.path}")
    }
    guard !seen_paths.contains(entry.path) else {
      raise @domain.BadRequest(message="duplicate manifest path: \{entry.path}")
    }
    seen_paths[entry.path] = true
    guard valid_oid(entry.oid) && entry.size >= 0L else {
      raise @domain.BadRequest(message="invalid manifest entry digest or size")
    }
    guard entry.content_type.length() <= 128 else {
      raise @domain.BadRequest(message="manifest entry content_type too long")
    }
    oids.push(entry.oid)
    total_bytes += entry.size
  }
  let storage_scope = repo_storage_scope(scope.id)
  let existing = @queries.find_existing_cas_oids(self.pool, storage_scope, oids)
  for entry in sorted {
    match existing.get(entry.oid) {
      Some(stored_size) if stored_size == entry.size => ()
      _ =>
        raise @domain.BadRequest(
          message="manifest references missing or mismatched CAS object: \{entry.oid}",
        )
    }
  }
  let manifest : DirectoryManifest = {
    version: 1,
    hash_algo: "sha256",
    entries: sorted,
  }
  let payload = ToJson::to_json(manifest).stringify()
  let payload_bytes = @utf8.encode(payload)
  guard payload_bytes.length() <= 4194304 else {
    raise @domain.BadRequest(message="manifest JSON exceeds 4 MiB limit")
  }
  let manifest_oid = @crypto.bytes_to_hex_string(@crypto.sha256(payload_bytes))
  let now = (self.clock)()
  let entry_count = sorted.length().to_int64()
  self.pool.with_transaction(tx => {
    @queries.save_manifest(
      tx, storage_scope, manifest_oid, payload, entry_count, total_bytes, now,
    )
  })
  { manifest_oid, manifest, entry_count, total_bytes, created_at: now, }
}

///|
pub async fn Service::get_manifest(
  self : Service,
  scope : @repository.RepositoryScope,
  manifest_oid : String,
) -> StoredManifest? {
  guard valid_oid(manifest_oid) else {
    raise @domain.BadRequest(message="invalid manifest OID")
  }
  let storage_scope = repo_storage_scope(scope.id)
  guard @queries.find_manifest(self.pool, storage_scope, manifest_oid)
    is Some(row) else {
    return None
  }
  let manifest : DirectoryManifest = @json.from_json(
    @json.parse(row.payload_json),
  ) catch {
    _ => raise @domain.BadRequest(message="corrupt stored manifest")
  }
  Some({
    manifest_oid: row.manifest_oid,
    manifest,
    entry_count: row.entry_count,
    total_bytes: row.total_bytes,
    created_at: row.created_at,
  })
}

///|
/// Run one lease-safe Mark-Sweep GC + physical blob cleanup cycle.
/// Active upload sessions and objects younger than `grace_ms` are always
/// protected against deletion.
pub async fn Service::run_gc_once(
  self : Service,
  grace_ms~ : Int64 = default_gc_grace_ms,
  cleanup_delay_ms~ : Int64 = 0L,
  batch_limit~ : Int32 = 100,
) -> GcReport {
  let now = (self.clock)()
  let (expired_sessions, swept_objects) = self.pool.with_transaction(tx => {
    ignore(@queries.sweep_expired_lfs_tokens(tx, now))
    ignore(@queries.sweep_expired_scope_tokens(tx, now))
    let expired = @queries.sweep_expired_upload_sessions(tx, now, batch_limit)
    let swept = @queries.sweep_unreferenced_objects(
      tx, now, grace_ms, cleanup_delay_ms, batch_limit,
    )
    let (xet_expired, xet_swept) = @queries.sweep_xet_gc(
      tx, now, grace_ms, cleanup_delay_ms, batch_limit,
    )
    (expired + xet_expired, swept + xet_swept)
  })
  let intents = @queries.due_cleanup_intents(self.pool, now, batch_limit)
  let mut deleted_blobs = 0
  for intent in intents {
    let ok = try {
      let store = self.store(intent.storage_location)
      store.remove(intent.storage_key)
      true
    } catch {
      err => {
        let backoff = 60000L * (intent.attempts + 1L)
        @queries.fail_cleanup_intent(
          self.pool,
          intent.id,
          now + backoff,
          err.to_string(),
        )
        false
      }
    }
    if ok {
      @queries.complete_cleanup_intent(self.pool, intent.id)
      deleted_blobs += 1
    }
  }
  { expired_sessions, swept_objects, deleted_blobs, }
}

///|
/// Issue a short-lived repository- and operation-scoped LFS auth token for SSH
/// `git-lfs-authenticate`.
pub async fn Service::issue_ssh_lfs_token(
  self : Service,
  repository_id : @ids.RepositoryId,
  write~ : Bool,
  actor_id? : Int64,
  deploy_key_id? : Int64,
) -> (String, Int32) {
  guard actor_id is Some(_) || deploy_key_id is Some(_) else {
    raise @domain.Unauthorized(message="missing SSH LFS principal")
  }
  let token = "mhlfs_" + @identity.random_hex(32)
  let token_hash = @identity.hash_token(token)
  let now = (self.clock)()
  let expires_at = now + self.session_ttl_ms
  let operation = if write { "upload" } else { "download" }
  self.pool.with_transaction(tx => {
    @queries.create_lfs_token(
      tx,
      token_hash,
      "ssh_auth",
      repository_id,
      actor_id,
      deploy_key_id,
      operation,
      None,
      expires_at,
    )
  })
  (token, (self.session_ttl_ms / 1000L).to_int())
}

///|
/// Verify a short-lived `mhlfs_` token issued by SSH `git-lfs-authenticate`.
pub async fn Service::verify_ssh_lfs_token(
  self : Service,
  token : String,
  repository_id : @ids.RepositoryId,
  write~ : Bool,
) -> LfsAuthGrant? {
  guard token.has_prefix("mhlfs_") && token.length() == 70 else { return None }
  let now = (self.clock)()
  guard @queries.find_lfs_token_by_hash(self.pool, @identity.hash_token(token))
    is Some(row) else {
    return None
  }
  guard row.kind == "ssh_auth" &&
    row.repository_id == repository_id &&
    row.expires_at_ms > now else {
    return None
  }
  let token_write = row.operation == "upload"
  guard !write || token_write else { return None }
  Some({
    repository_id: row.repository_id,
    actor_id: row.actor_id,
    deploy_key_id: row.deploy_key_id,
    write: token_write,
  })
}

///|
/// Issue a short-lived download token bound to one repository and OID for
/// local filesystem streaming downloads.
pub async fn Service::issue_download_token(
  self : Service,
  repository_id : @ids.RepositoryId,
  oid : String,
  actor_id? : Int64,
) -> (String, Int32) {
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  let token = "mhlfsd_" + @identity.random_hex(32)
  let token_hash = @identity.hash_token(token)
  let now = (self.clock)()
  let expires_at = now + self.session_ttl_ms
  self.pool.with_transaction(tx => {
    @queries.create_lfs_token(
      tx,
      token_hash,
      "download",
      repository_id,
      actor_id,
      None,
      "download",
      Some(oid),
      expires_at,
    )
  })
  (token, (self.session_ttl_ms / 1000L).to_int())
}

///|
/// Verify a short-lived `mhlfsd_` download token.
pub async fn Service::verify_download_token(
  self : Service,
  token : String,
) -> LfsDownloadGrant? {
  guard token.has_prefix("mhlfsd_") && token.length() == 71 else { return None }
  let now = (self.clock)()
  guard @queries.find_lfs_token_by_hash(self.pool, @identity.hash_token(token))
    is Some(row) else {
    return None
  }
  guard row.kind == "download" &&
    row.expires_at_ms > now &&
    row.oid is Some(oid) else {
    return None
  }
  Some({ repository_id: row.repository_id, oid, actor_id: row.actor_id, })
}

///|
/// Resolve and verify an `mhlfs_` token against a transport `RepoId` (works for
/// both public and private repositories without leaking repository existence).
pub async fn Service::resolve_ssh_lfs_token(
  self : Service,
  token : String,
  repo : @domain.RepoId,
  write~ : Bool,
) -> (LfsAuthGrant, @repository.RepositoryScope)? {
  guard token.has_prefix("mhlfs_") && token.length() == 70 else { return None }
  let now = (self.clock)()
  guard @queries.find_lfs_token_by_hash(self.pool, @identity.hash_token(token))
    is Some(row) else {
    return None
  }
  guard row.kind == "ssh_auth" && row.expires_at_ms > now else { return None }
  let token_write = row.operation == "upload"
  guard !write || token_write else { return None }
  guard @queries.find_repository_scope(self.pool, repo.owner, repo.name)
    is Some((repo_id, team_id)) &&
    repo_id == row.repository_id else {
    return None
  }
  let scope : @repository.RepositoryScope = { id: repo_id, repo, team_id, }
  let grant : LfsAuthGrant = {
    repository_id: row.repository_id,
    actor_id: row.actor_id,
    deploy_key_id: row.deploy_key_id,
    write: token_write,
  }
  Some((grant, scope))
}

///|
/// Verify an upload session using only its bearer upload session token and the
/// target repository path (works for both public and private repositories).
pub async fn Service::verify_upload_by_session(
  self : Service,
  repo : @domain.RepoId,
  spec : ObjectSpec,
  token : String,
) -> Unit {
  guard !token.is_empty() && token.length() <= 128 else {
    raise @domain.Unauthorized(message="invalid upload session token")
  }
  guard @queries.find_upload_session_by_hash(
      self.pool,
      @identity.hash_token(token),
    )
    is Some(session) else {
    raise @domain.Unauthorized(message="invalid upload session token")
  }
  guard @queries.find_repository_scope(self.pool, repo.owner, repo.name)
    is Some((repo_id, team_id)) &&
    session.repository_id == Some(repo_id) else {
    raise @domain.Unauthorized(
      message="upload session does not match repository",
    )
  }
  let scope : @repository.RepositoryScope = { id: repo_id, repo, team_id, }
  self.verify_upload(scope, spec, token~)
}

///|
pub async fn Service::find_object_size(
  self : Service,
  repository_id : @ids.RepositoryId,
  oid : String,
) -> Int64? {
  guard valid_oid(oid) else { return None }
  @queries.find_repo_lfs_object(self.pool, repository_id, oid).map(row => {
    row.size
  })
}

///|
pub async fn Service::active_user_name_key(
  self : Service,
  user_id : Int64,
) -> String? {
  @queries.active_user_name_key(self.pool, user_id)
}

///|
pub async fn Service::deploy_key_valid(
  self : Service,
  deploy_key_id : Int64,
  repository_id : @ids.RepositoryId,
  require_write~ : Bool,
) -> Bool {
  @queries.deploy_key_valid(
    self.pool,
    deploy_key_id,
    repository_id,
    require_write,
  )
}

///|
/// Store and commit raw bytes directly into a CAS `storage_scope` (used by
/// in-process callers such as repository attachments). Content-addressed and
/// deduplicated within `storage_scope`; supports both Local FS and S3 backends.
pub async fn Service::put_scoped_bytes(
  self : Service,
  storage_scope : String,
  bytes : Bytes,
) -> (String, Int64) {
  let oid = @crypto.bytes_to_hex_string(@crypto.sha256(bytes))
  let size = bytes.length().to_int64()
  guard size >= 0L && size <= self.max_object_bytes else {
    raise @domain.BadRequest(message="CAS object size exceeds allowed limit")
  }
  if @queries.find_cas_object(self.pool, storage_scope, oid) is Some(existing) {
    guard existing.size == size else {
      raise @domain.BadRequest(
        message="object size does not match stored CAS digest",
      )
    }
    return (oid, size)
  }
  let location = self.destination()
  let store = self.store(location)
  let storage_key = storage_key_for(storage_scope, oid)
  let sent : Ref[Bool] = { val: false, }
  let info = store.put_stream(storage_key, size, oid, fn() {
    if sent.val {
      None
    } else {
      sent.val = true
      Some(bytes)
    }
  }) catch {
    @storage.IntegrityFailure =>
      raise @domain.BadRequest(
        message="stored object size or SHA-256 digest does not match",
      )
    err => raise err
  }
  guard info.size == size && info.digest == "sha256:" + oid else {
    raise @domain.BadRequest(message="stored object integrity mismatch")
  }
  let now = (self.clock)()
  self.pool.with_transaction(tx => {
    @queries.upsert_cas_object(
      tx, storage_scope, oid, size, location, storage_key, now,
    )
  })
  (oid, size)
}

///|
/// Read a committed CAS object's full bytes from `storage_scope` (used by
/// in-process callers such as repository attachments).
pub async fn Service::read_scoped_bytes(
  self : Service,
  storage_scope : String,
  oid : String,
) -> Bytes? {
  guard valid_oid(oid) else { return None }
  guard @queries.find_cas_object(self.pool, storage_scope, oid) is Some(row) else {
    return None
  }
  let store = self.store(row.storage_location)
  let buf = Buffer(capacity=row.size.to_int())
  store.with_reader(row.storage_key, row.size, async fn(reader) {
    while reader.read() is Some(chunk) {
      buf.write_bytesview(chunk)
    }
  })
  Some(buf.to_bytes())
}

///|
/// Plan an upload for a single object inside an organization/service isolated
/// CAS scope (e.g. `org_<org_id>_moonchat`). Deduplicates instantly if already
/// committed in the same `(organization_id, service)` scope.
pub async fn Service::plan_org_upload(
  self : Service,
  organization_id : Int64,
  service : String,
  actor : @domain.CurrentUser?,
  spec : ObjectSpec,
) -> UploadPlan {
  guard valid_cas_service_name(service) else {
    raise @domain.BadRequest(message="invalid CAS service name")
  }
  self.validate_spec(spec)
  let storage_scope = org_storage_scope(organization_id, service)
  let now = (self.clock)()
  let actor_id = actor.map(u => u.id.0)
  let expires_in = (self.session_ttl_ms / 1000L).to_int()
  if @queries.find_cas_object(self.pool, storage_scope, spec.oid)
    is Some(existing) {
    guard existing.size == spec.size else {
      raise @domain.BadRequest(
        message="object size does not match stored CAS digest",
      )
    }
    self.pool.with_transaction(tx => {
      @queries.bind_org_cas_object(
        tx,
        organization_id,
        service,
        spec.oid,
        storage_scope,
        spec.size,
        actor_id,
        now,
      )
    })
    return {
      oid: spec.oid,
      size: spec.size,
      already_present: true,
      session_token: None,
      presigned_put: None,
      expires_in,
    }
  }
  let used = @queries.org_cas_total_bytes(self.pool, organization_id, service)
  guard spec.size <= self.repo_quota_bytes - used else {
    raise @domain.BadRequest(message="organization CAS storage quota exceeded")
  }
  let location = self.destination()
  let store = self.store(location)
  let staging_key = storage_key_for(storage_scope, spec.oid)
  let presigned_put = if store.is_s3() {
    store.presign_put(staging_key, spec.size, spec.oid, expires_in~)
  } else {
    None
  }
  let token = @identity.random_hex(32)
  let token_hash = @identity.hash_token(token)
  let expires_at = now + self.session_ttl_ms
  ignore(
    self.pool.with_transaction(tx => {
      @queries.create_org_upload_session(
        tx,
        token_hash,
        storage_scope,
        organization_id,
        service,
        spec.oid,
        spec.size,
        location,
        staging_key,
        actor_id,
        expires_at,
      )
    }),
  )
  {
    oid: spec.oid,
    size: spec.size,
    already_present: false,
    session_token: Some(token),
    presigned_put,
    expires_in,
  }
}

///|
/// Verify and finalize an organization/service CAS upload (required after S3
/// presigned PUT; idempotent after Local FS streaming PUT).
pub async fn Service::verify_org_upload(
  self : Service,
  organization_id : Int64,
  service : String,
  spec : ObjectSpec,
  token? : String,
) -> Unit {
  guard valid_cas_service_name(service) else {
    raise @domain.BadRequest(message="invalid CAS service name")
  }
  self.validate_spec(spec)
  if @queries.find_org_cas_object(self.pool, organization_id, service, spec.oid)
    is Some(bound) {
    guard bound.size == spec.size else {
      raise @domain.BadRequest(message="verified object size mismatch")
    }
    return
  }
  let storage_scope = org_storage_scope(organization_id, service)
  let now = (self.clock)()
  let session = match token {
    Some(raw) => {
      guard !raw.is_empty() && raw.length() <= 128 else {
        raise @domain.Unauthorized(message="invalid CAS verify token")
      }
      @queries.find_upload_session_by_hash(self.pool, @identity.hash_token(raw))
    }
    None =>
      @queries.find_latest_open_org_session(
        self.pool,
        organization_id,
        service,
        storage_scope,
        spec.oid,
        now,
      )
  }
  guard session is Some(session) &&
    session.organization_id == Some(organization_id) &&
    session.service == Some(service) &&
    session.storage_scope == storage_scope &&
    session.oid == spec.oid &&
    session.expected_size == spec.size else {
    raise @domain.NotFound(message="matching CAS upload session not found")
  }
  if session.completed_at_ms is Some(_) {
    guard @queries.find_org_cas_object(
        self.pool,
        organization_id,
        service,
        spec.oid,
      )
      is Some(_) else {
      raise @domain.NotFound(message="verified CAS object not found")
    }
    return
  }
  guard session.expires_at_ms > now else {
    raise @domain.Unauthorized(message="CAS upload session expired")
  }
  let store = self.store(session.storage_location)
  let valid = store.verify_digest(
    session.staging_key,
    session.expected_size,
    session.oid,
  )
  guard valid else {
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
      message="uploaded object failed SHA-256 or size verification",
    )
  }
  let committed_at = (self.clock)()
  self.pool.with_transaction(tx => {
    ignore(@queries.complete_upload_session(tx, session.id, committed_at))
    @queries.upsert_cas_and_bind_org(
      tx,
      session.storage_scope,
      organization_id,
      service,
      session.oid,
      session.expected_size,
      session.storage_location,
      session.staging_key,
      session.actor_id,
      committed_at,
    )
  })
}

///|
/// Plan a download for a single CAS object bound to `(organization_id, service)`.
pub async fn Service::plan_org_download(
  self : Service,
  organization_id : Int64,
  service : String,
  oid : String,
  expires_in~ : Int32 = 900,
) -> DownloadPlan? {
  guard valid_cas_service_name(service) else {
    raise @domain.BadRequest(message="invalid CAS service name")
  }
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  guard @queries.find_org_cas_object(self.pool, organization_id, service, oid)
    is Some(row) else {
    return None
  }
  let store = self.store(row.storage_location)
  let presigned_get = if store.is_s3() {
    store.presign_get(row.storage_key, expires_in~)
  } else {
    None
  }
  Some({
    oid: row.oid,
    size: row.size,
    storage_location: row.storage_location,
    storage_key: row.storage_key,
    presigned_get,
  })
}

///|
/// Stream an organization/service-bound CAS object in O(1) memory.
pub async fn Service::with_org_object_reader(
  self : Service,
  organization_id : Int64,
  service : String,
  oid : String,
  consume : async (Int64, @storage.Reader) -> Unit,
) -> Bool {
  guard valid_cas_service_name(service) else {
    raise @domain.BadRequest(message="invalid CAS service name")
  }
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  guard @queries.find_org_cas_object(self.pool, organization_id, service, oid)
    is Some(row) else {
    return false
  }
  let store = self.store(row.storage_location)
  store.with_reader(row.storage_key, row.size, reader => {
    consume(row.size, reader)
  })
  true
}

///|
/// Stream any committed CAS object by explicit `(storage_scope, oid)` (used by
/// short-lived scoped download tokens).
pub async fn Service::with_scoped_object_reader(
  self : Service,
  storage_scope : String,
  oid : String,
  consume : async (Int64, @storage.Reader) -> Unit,
) -> Bool {
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  guard @queries.find_cas_object(self.pool, storage_scope, oid) is Some(row) else {
    return false
  }
  let store = self.store(row.storage_location)
  store.with_reader(row.storage_key, row.size, reader => {
    consume(row.size, reader)
  })
  true
}

///|
/// Unbind an organization/service CAS object so GC can reclaim unreferenced blobs.
pub async fn Service::delete_org_object(
  self : Service,
  organization_id : Int64,
  service : String,
  oid : String,
) -> Bool {
  guard valid_cas_service_name(service) else {
    raise @domain.BadRequest(message="invalid CAS service name")
  }
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  self.pool.with_transaction(tx => {
    @queries.delete_org_cas_object(tx, organization_id, service, oid)
  })
}

///|
/// Issue a short-lived `mhcasd_` download token bound to `(storage_scope, oid)`
/// for Local FS streaming downloads.
pub async fn Service::issue_scope_download_token(
  self : Service,
  storage_scope : String,
  oid : String,
  actor_id? : Int64,
) -> (String, Int32) {
  guard valid_oid(oid) else {
    raise @domain.BadRequest(message="invalid SHA-256 object ID")
  }
  let token = "mhcasd_" + @identity.random_hex(32)
  let token_hash = @identity.hash_token(token)
  let now = (self.clock)()
  let expires_at = now + self.session_ttl_ms
  self.pool.with_transaction(tx => {
    @queries.create_scope_token(
      tx, token_hash, storage_scope, oid, actor_id, expires_at,
    )
  })
  (token, (self.session_ttl_ms / 1000L).to_int())
}

///|
/// Verify a short-lived `mhcasd_` scoped download token.
pub async fn Service::verify_scope_download_token(
  self : Service,
  token : String,
) -> CasDownloadGrant? {
  guard token.has_prefix("mhcasd_") && token.length() == 71 else { return None }
  let now = (self.clock)()
  guard @queries.find_scope_token_by_hash(
      self.pool,
      @identity.hash_token(token),
    )
    is Some(row) else {
    return None
  }
  guard row.expires_at_ms > now else { return None }
  Some({
    storage_scope: row.storage_scope,
    oid: row.oid,
    actor_id: row.actor_id,
  })
}
