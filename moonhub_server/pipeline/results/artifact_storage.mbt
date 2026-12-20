///|
pub struct ArtifactBlob {
  id : Int64
  priv store : @storage.Store
  priv key : String
  priv downloads : @async.Semaphore
  size : Int64
  digest : String
}

///|
async fn artifact_blob_access(
  tx : @database.DbReadSnapshot,
  id : Int64,
  sig : String,
  operation : String,
  now : Int64,
  block~ : String = "",
) -> @runtime_db.BlobGrant {
  guard sig.length() == 64 else {
    raise @domain.Unauthorized(message="invalid artifact capability")
  }
  let row = match
    @runtime_db.blob_grant(
      tx,
      id,
      @identity.hash_token(sig),
      operation,
      now,
      block,
    ) {
    InvalidCapability =>
      raise @domain.Unauthorized(
        message="artifact capability expired or invalid",
      )
    ScopeMismatch =>
      raise @domain.Forbidden(message="artifact capability scope mismatch")
    Granted(row) => row
  }
  guard operation == "read" || row.attempt_id == row.live_attempt_id else {
    raise @domain.Forbidden(message="artifact capability scope mismatch")
  }
  if row.kind == "cache" {
    guard row.cache_scope is Some(scope) && row.scope is Some(_) else {
      raise @domain.Forbidden(message="cache scope mismatch")
    }
    let scopes = nonempty_cache_scopes([
      row.scope.unwrap_or(""),
      row.base_scope.unwrap_or(""),
      row.default_scope.unwrap_or(""),
    ])
    guard scopes.contains(scope) else {
      raise @domain.Forbidden(message="cache scope mismatch")
    }
    guard operation != "write" || scope == scopes[0] else {
      raise @domain.Forbidden(message="cache scope is read-only")
    }
  } else {
    guard row.run_id == row.live_run_id ||
      (operation == "read" && row.reused_by_live_run) else {
      raise @domain.Forbidden(message="artifact run mismatch")
    }
  }
  row
}

///|
pub async fn Service::authorize_artifact_blob(
  self : Service,
  id : Int64,
  sig : String,
  operation : String,
) -> Unit {
  self.pool.with_client(client => {
    client.with_read_snapshot(tx => {
      ignore(artifact_blob_access(tx, id, sig, operation, (self.clock)()))
    })
  })
}

///|
// Read the current run or repository usage and the target artifact's usage
// under the same writer lock. The replaced block is still included in both.
async fn block_usage(
  tx : @database.DbTransaction,
  row : @runtime_db.BlobGrant,
) -> (Int64, Int64, Int64) {
  let cache = row.kind == "cache"
  @queries.block_usage(
    tx,
    cache,
    if cache {
      row.repository_id.0
    } else {
      row.run_id.0
    },
    row.id,
  )
}

///|
pub async fn Service::stage_artifact_block(
  self : Service,
  root : String,
  id : Int64,
  sig : String,
  block : String,
  bytes : Bytes,
) -> Unit {
  guard !block.is_empty() &&
    block.length() <= 128 &&
    block
    .iter()
    .all(ch => {
      ch.is_ascii_alphabetic() ||
      ch.is_ascii_digit() ||
      ['+', '/', '='].contains(ch)
    }) &&
    bytes.length() > 0 &&
    bytes.length() <= 134217728 else {
    raise @domain.BadRequest(message="invalid or oversized artifact block")
  }
  let file = @identity.random_hex(32)
  let size = bytes.length().to_int64()
  let digest = @crypto.bytes_to_hex_string(@crypto.sha256(bytes))
  let reservation : (String, String, Bool)? = self.pool.with_client(client => {
    client.with_transaction(tx => {
      let now = (self.clock)()
      let row = artifact_blob_access(tx.reader(), id, sig, "write", now, block~)
      let cache = row.kind == "cache"
      guard cache || bytes.length() <= maximum_artifact_block_bytes else {
        raise @domain.BadRequest(message="block size exceeded")
      }
      let state : String = row.state
      if cache &&
        ["uploaded", "ready"].contains(state) &&
        row.old_size == size &&
        row.old_digest == Some(digest) {
        return None
      }
      guard state == "pending" else {
        raise @runtime.Conflict("artifact already committed")
      }
      let evicted = cache && make_cache_space(tx, row, size)
      let key : String = row.storage_key
      let location : String = row.storage_location
      @queries.reserve_blob(tx, location, key + "/" + file, now)
      Some((key, location, evicted))
    })
  })
  guard reservation is Some((key, location, evicted)) else { return }
  if evicted {
    // Reclaim only after committing tombstones. Cleanup may take enough time
    // for the grant to change, so check it again before writing.
    self.cleanup_artifacts(root)
    self.authorize_artifact_blob(id, sig, "write")
  }
  let store = self.blob_store(root, location)
  let filename = key + "/" + file
  let mut committed = false
  // A failed or cancelled filesystem write can leave a partial file too.
  defer (if !committed {
    @async.protect_from_cancel(() => {
      @async.with_timeout(5000, () => store.remove(filename)) catch {
        _ => ()
      }
    })
  })
  store.put(filename, bytes)
  let old_file : String? = self.pool.with_client(client => {
    client.with_transaction(tx => {
      let row = artifact_blob_access(
        tx.reader(),
        id,
        sig,
        "write",
        (self.clock)(),
        block~,
      )
      guard row.state == "pending" &&
        row.storage_location == location &&
        row.storage_key == key else {
        raise @runtime.Conflict("artifact already committed")
      }
      let (total, own, count) = block_usage(tx, row)
      let old_file : String? = row.old_file
      let delta = size - row.old_size
      let is_cache = row.kind == "cache"
      if is_cache && total + delta > 10737418240L {
        raise @domain.BadRequest(
          message="cache storage quota exceeded; cleanup required",
        )
      }
      let byte_limit = if is_cache {
        maximum_cache_bytes
      } else {
        maximum_artifact_bytes
      }
      guard own + delta <= byte_limit &&
        (is_cache || total + delta <= 4294967296L) else {
        raise @domain.BadRequest(message="artifact byte quota exceeded")
      }
      let block_limit = if is_cache {
        64L
      } else {
        maximum_artifact_blocks.to_int64()
      }
      guard count < block_limit || old_file is Some(_) else {
        raise @domain.BadRequest(message="artifact block count exceeded")
      }
      @queries.stage_block(tx, id, block, file, size, digest)
      @queries.release_blob(tx, location, filename)
      if old_file is Some(old) {
        @queries.reserve_blob(tx, location, key + "/" + old, (self.clock)())
      }
      old_file
    })
  })
  committed = true
  // Replacing a staged block must not leak files or charge the old bytes twice.
  if old_file is Some(old) {
    store.remove(key + "/" + old) catch {
      _ => ()
    }
  }
}

///|
pub async fn Service::commit_artifact_blocks(
  self : Service,
  root : String,
  id : Int64,
  sig : String,
  blocks : Array[String],
) -> Unit {
  guard !blocks.is_empty() && blocks.length() <= maximum_artifact_blocks else {
    raise @domain.BadRequest(message="invalid artifact block list")
  }
  let seen : Map[String, Bool] = Map([])
  for block in blocks {
    guard !seen.contains(block) else {
      raise @domain.BadRequest(message="duplicate artifact block")
    }
    seen[block] = true
  }
  let order = ToJson::to_json(blocks).stringify()
  let generation = @identity.random_hex(32)
  let pending : (String, String, Array[@storage.Part], Int64)? = self.pool.with_client(client => {
      client.with_transaction(tx => {
        let row = artifact_blob_access(
          tx.reader(),
          id,
          sig,
          "write",
          (self.clock)(),
        )
        let is_cache = row.kind == "cache"
        guard !is_cache || blocks.length() <= 64 else {
          raise @domain.BadRequest(message="cache block count exceeded")
        }
        let byte_limit = if is_cache {
          maximum_cache_bytes
        } else {
          maximum_artifact_bytes
        }
        let state : String = row.state
        if ["uploaded", "ready"].contains(state) && row.block_order == order {
          return None
        }
        guard state == "pending" else {
          raise @runtime.Conflict("artifact commit already started")
        }
        let staged = @queries.staged_blocks(tx, id)
        let files = [
          for block in blocks => {
            guard staged.get(block) is Some(entry) else {
              raise @domain.BadRequest(message="artifact block missing")
            }
            (
              {
                key: row.storage_key + "/" + entry.file_key,
                size: entry.size,
                digest: entry.digest,
              } : @storage.Part)
          }
        ]
        @queries.begin_assembly(tx, generation, order, id)
        let key : String = row.storage_key
        let location : String = row.storage_location
        @queries.reserve_blob(
          tx,
          location,
          key + "/archive-" + generation,
          (self.clock)(),
        )
        Some((key, location, files, byte_limit))
      })
    },
  )
  guard pending is Some((key, location, files, byte_limit)) else { return }
  let store = self.blob_store(root, location)
  let output_path = key + "/archive-" + generation
  let mut success = false
  // Register recovery before opening the destination, which itself can fail.
  defer (if !success {
    @async.protect_from_cancel(() => {
      @async.with_timeout(5000, () => store.remove(output_path))
    }) catch {
      _ => ()
    }
    @async.protect_from_cancel(() => {
      self.pool.with_client(client => {
        @queries.reset_assembly(client, id, generation)
      })
    }) catch {
      _ => ()
    }
  })
  let total = files.fold(init=0L, (sum, part) => sum + part.size)
  guard total <= byte_limit else {
    raise @domain.BadRequest(message="artifact exceeds byte limit")
  }
  let info = store.compose(output_path, files)
  guard info.size == total else {
    raise @domain.BadRequest(message="artifact size mismatch")
  }
  let digest = info.digest
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      ignore(
        artifact_blob_access(tx.reader(), id, sig, "write", (self.clock)()),
      )
      guard @queries.finish_assembly(tx, total, digest, id, generation) else {
        raise @runtime.Conflict("artifact commit superseded")
      }
      @queries.release_blob(tx, location, output_path)
    })
  })
  success = true
}

///|
pub async fn Service::artifact_blob(
  self : Service,
  root : String,
  id : Int64,
  sig : String,
) -> ArtifactBlob {
  self.pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let row = artifact_blob_access(tx, id, sig, "read", (self.clock)())
      guard row.state == "ready" else {
        raise @domain.NotFound(message="artifact not finalized")
      }
      {
        id,
        store: self.blob_store(root, row.storage_location),
        downloads: self.downloads,
        key: row.storage_key + "/archive-" + row.generation,
        size: row.size,
        digest: row.digest,
      }
    })
  })
}

///|
pub async fn Service::cleanup_artifacts(self : Service, root : String) -> Unit {
  let now = (self.clock)()
  let mut complete = true
  let rows = self.pool.with_client(client => {
    @queries.expire_artifacts(client, now)
  })
  for row in rows {
    let id : Int64 = row.id
    let key : String = row.storage_key
    let location : String = row.location
    try {
      self.blob_store(root, location).remove_namespace(key)
      self.pool.with_client(client => {
        client.with_transaction(tx => {
          @queries.finish_namespace_cleanup(tx, id, location, key)
        })
      })
    } catch {
      _ => {
        complete = false
        self.pool.with_client(client => {
          client.with_transaction(tx => {
            @queries.defer_blob_cleanup(
              tx,
              location,
              key,
              "namespace",
              (self.clock)(),
            )
          })
        })
      }
    }
  }
  self.pool.with_client(client => {
    @queries.expire_runtime(client, now)
    @oidc_db.expire_runtime(client, now)
  })
  if !self.cleanup_blob_garbage(root) {
    complete = false
  }
  let legacy = self.blob_store(root, "legacy-fs")
  let mut removed = 0
  legacy.visit_filesystem_namespaces(key => {
    let exists = self.pool.with_client(client => {
      @queries.namespace_in_use(client, key)
    })
    if !exists {
      legacy.remove_namespace(key)
      removed += 1
    }
    removed < 100
  })
  guard complete else {
    raise @domain.BadRequest(message="blob cleanup incomplete; will retry")
  }
}

///|
pub async fn Service::user_artifact(
  self : Service,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  run_id : @ids.RunId,
  id : Int64,
) -> ArtifactBlob {
  let scope = @repository.repository_scope(self.pool, actor, repo)
  @repository.authorize_repository(self.pool, actor, repo, Read)
  self.pool.with_client(client => {
    guard @queries.user_artifact(client, id, run_id, scope.id, (self.clock)())
      is Some(row) else {
      raise @domain.NotFound(message="artifact not found")
    }
    {
      id,
      store: self.blob_store(root, row.storage_location),
      downloads: self.downloads,
      key: row.storage_key + "/archive-" + row.generation,
      size: row.size,
      digest: row.digest,
    }
  })
}

///|
pub async fn Service::artifact_block_limit(
  self : Service,
  id : Int64,
  sig : String,
) -> Int32 {
  self.pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let row = artifact_blob_access(tx, id, sig, "write", (self.clock)())
      if row.kind == "cache" {
        134217728
      } else {
        maximum_artifact_block_bytes
      }
    })
  })
}
