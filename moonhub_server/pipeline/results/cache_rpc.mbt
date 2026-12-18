///|
#derive(FromJson)
priv struct CacheEntry {
  key : String
  version : String
}

///|
#derive(FromJson)
priv struct FinalizeCache {
  size_bytes : String
}

///|
#derive(FromJson)
priv struct LookupCache {
  restore_keys : Array[String]?
}

///|
#derive(ToJson)
priv struct UploadResponse {
  ok : Bool
  signed_upload_url : String
}

///|
#derive(ToJson)
priv struct ReservationConflict {
  ok : Bool
  message : String
}

///|
#derive(ToJson)
priv struct CacheFinalized {
  ok : Bool
  entry_id : String
}

///|
#derive(ToJson)
priv struct CacheDownload {
  ok : Bool
  matched_key : String
  signed_download_url : String
}

///|
#derive(ToJson)
priv struct CacheMiss {
  ok : Bool
}

///|
fn cache_string(value : String, name : String, maximum : Int32) -> String raise {
  guard !value.is_empty() &&
    @utf8.encode(value).length() <= maximum &&
    value.iter().all(ch => ch.to_int() >= 32 && ch.to_int() != 127) &&
    !value.contains(",") else {
    raise @domain.BadRequest(message="invalid cache " + name)
  }
  value
}

///|
pub async fn Service::cache_rpc(
  self : Service,
  token : String,
  operation : String,
  payload : Json,
) -> Json {
  guard token.length() <= 4096 && payload is Object(fields) else {
    raise @domain.BadRequest(message="invalid cache RPC")
  }
  // Metadata supplied by downloaded code never selects an authorization scope.
  for name, _ in fields {
    guard ["key", "version", "size_bytes", "restore_keys", "metadata"].contains(
      name,
    ) else {
      raise @domain.BadRequest(message="unknown cache field")
    }
  }
  let entry : CacheEntry = decode_rpc(payload)
  let key = cache_string(entry.key, "key", 512)
  let version = cache_string(entry.version, "version", 256)
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      let now = (self.clock)()
      let access = @runtime_db.artifact_access(
        tx.reader(),
        @identity.hash_token(token),
        now,
      )
      let scopes = cache_scopes(tx.reader(), access)
      @queries.expire_cache(tx, access.repository_id, now)
      match operation {
        "CreateCacheEntry" => {
          let existing = @queries.cache_reservation(
            tx,
            access.repository_id,
            scopes[0],
            key,
            version,
          )
          if existing is Some(row) {
            if ["pending", "uploaded"].contains(row.state) &&
              row.attempt_id == access.attempt_id {
              return ToJson::to_json(UploadResponse::{
                ok: true,
                signed_upload_url: artifact_capability(
                  tx,
                  access,
                  row.id,
                  "write",
                  now,
                ),
              })
            }
            return ToJson::to_json(ReservationConflict::{
              ok: false,
              message: "cache already exists or is reserved",
            })
          }
          let count : Int64 = @queries.cache_count(tx, access.repository_id)
          guard count < 1100L else {
            raise @domain.BadRequest(
              message="cache entry quota exceeded; cleanup pending",
            )
          }
          let active : Int64 = @queries.active_cache_count(
            tx,
            access.repository_id,
          )
          if active >= 1000L {
            let victim = @queries.oldest_entry(tx, access.repository_id)
            guard victim is Some(id) else {
              raise @domain.BadRequest(message="cache entry quota exceeded")
            }
            @queries.evict_cache(tx, id)
          }
          let pending : Int64 = @queries.pending_cache_count(
            tx,
            access.repository_id,
          )
          guard pending < 100L else {
            raise @domain.BadRequest(message="too many cache reservations")
          }
          let id : Int64 = @queries.insert_cache_artifact(
            tx,
            access.repository_id,
            access.run_id,
            access.attempt_id,
            @identity.random_hex(32),
            @identity.random_hex(32),
            now,
          )
          self.capture_storage_location(tx, id, true)
          @queries.reserve_cache(
            tx,
            id,
            access.repository_id,
            scopes[0],
            key,
            version,
            now,
          )
          ToJson::to_json(UploadResponse::{
            ok: true,
            signed_upload_url: artifact_capability(tx, access, id, "write", now),
          })
        }
        "FinalizeCacheEntryUpload" => {
          let request : FinalizeCache = decode_rpc(payload)
          let size = request.size_bytes
          let row = @queries.find_cache_upload(
            tx,
            access.repository_id,
            scopes[0],
            key,
            version,
            access.attempt_id,
            now,
          )
          guard row is Some(row) &&
            ["uploaded", "ready"].contains(row.state) &&
            size == row.size.to_string() else {
            raise @domain.BadRequest(
              message="cache upload incomplete or size mismatch",
            )
          }
          let id : Int64 = row.id
          @queries.finalize_cache(tx, id, now)
          ToJson::to_json(CacheFinalized::{
            ok: true,
            entry_id: id.to_string(),
          })
        }
        "GetCacheEntryDownloadURL" => {
          let keys = [key]
          guard fields.get("restore_keys") != Some(Json::null()) else {
            raise @domain.BadRequest(message="invalid restore keys")
          }
          let request : LookupCache = decode_rpc(payload)
          let values = request.restore_keys.unwrap_or([])
          guard values.length() <= 9 else {
            raise @domain.BadRequest(message="at most ten cache keys")
          }
          for value in values {
            keys.push(cache_string(value, "key", 512))
          }
          for scope in scopes {
            for lookup in keys {
              let row = @queries.lookup_cache(
                tx,
                access.repository_id,
                scope,
                version,
                now,
                lookup,
              )
              if row is Some(row) {
                let id : Int64 = row.id
                @queries.touch_cache(tx, id, now)
                return ToJson::to_json(CacheDownload::{
                  ok: true,
                  matched_key: row.key,
                  signed_download_url: artifact_capability(
                    tx, access, id, "read", now,
                  ),
                })
              }
            }
          }
          ToJson::to_json(CacheMiss::{ ok: false, })
        }
        _ => raise @domain.NotFound(message="unknown cache operation")
      }
    })
  })
}
