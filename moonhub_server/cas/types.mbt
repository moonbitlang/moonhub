///|
pub let default_max_object_bytes : Int64 = 5368709120L

///|
pub let default_repo_quota_bytes : Int64 = 21474836480L

///|
pub let max_batch_objects : Int32 = 100

///|
pub let max_missing_oids : Int32 = 1000

///|
pub let default_session_ttl_ms : Int64 = 900000L

///|
pub let default_gc_grace_ms : Int64 = 86400000L

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct ObjectSpec {
  oid : String
  size : Int64
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct UploadPlan {
  oid : String
  size : Int64
  already_present : Bool
  session_token : String?
  presigned_put : @storage.PresignedRequest?
  expires_in : Int32
}

///|
#derive(Eq, Debug)
pub(all) struct DownloadPlan {
  oid : String
  size : Int64
  storage_location : String
  storage_key : String
  presigned_get : @storage.PresignedRequest?
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct ManifestEntry {
  path : String
  oid : String
  size : Int64
  content_type : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct DirectoryManifest {
  version : Int32
  hash_algo : String
  entries : Array[ManifestEntry]
}

///|
#derive(Eq, Debug)
pub(all) struct StoredManifest {
  manifest_oid : String
  manifest : DirectoryManifest
  entry_count : Int64
  total_bytes : Int64
  created_at : Int64
}

///|
#derive(Eq, Debug)
pub(all) struct GcReport {
  expired_sessions : Int32
  swept_objects : Int32
  deleted_blobs : Int32
}

///|
#derive(Eq, Debug)
pub(all) struct LfsAuthGrant {
  repository_id : @ids.RepositoryId
  actor_id : Int64?
  deploy_key_id : Int64?
  write : Bool
}

///|
#derive(Eq, Debug)
pub(all) struct LfsDownloadGrant {
  repository_id : @ids.RepositoryId
  oid : String
  actor_id : Int64?
}

///|
/// Scope-isolated namespace for repository CAS objects.
/// Uses characters valid in `storage` object keys (`[A-Za-z0-9_-]`) and keeps
/// every repository in its own deduplication boundary to prevent cross-private-repo
/// confirmation-of-a-file side channels.
pub fn repo_storage_scope(repository_id : @ids.RepositoryId) -> String {
  "repo_" + repository_id.0.to_string()
}

///|
pub fn valid_oid(oid : String) -> Bool {
  oid.length() == 64 &&
  oid.iter().all(c => c.is_ascii_digit() || ('a' <= c && c <= 'f'))
}

///|
fn valid_manifest_path(path : String) -> Bool {
  if path.is_empty() ||
    path.length() > 512 ||
    path.has_prefix("/") ||
    path.has_suffix("/") ||
    path.contains("\\") ||
    path.contains("\u0000") {
    return false
  }
  path
  .split("/")
  .all(segment => {
    !segment.is_empty() &&
    segment != "." &&
    segment != ".." &&
    segment.iter().all(c => c.to_int() >= 32 && c.to_int() != 127)
  })
}
