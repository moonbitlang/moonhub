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
) -> @database.DbRow {
  guard sig.length() == 64 else {
    raise @domain.Unauthorized(message="invalid artifact capability")
  }
  let row = tx.query_opt(
    (
      $|SELECT art.*, live.id AS live_attempt_id, live.run_id AS live_run_id,
      $| COALESCE(loc.location,'legacy-fs') AS storage_location,
      $| old.file_key AS old_file, old.digest AS old_digest, COALESCE(old.size,0) AS old_size,
      $| cache.scope AS cache_scope, scopes.scope, scopes.base_scope, scopes.default_scope
      $|FROM pipeline_artifact_capability cap
      $|JOIN pipeline_artifact_runtime runtime ON runtime.token_hash=cap.runtime_hash
      $|JOIN (\{@runtime.running_attempt_sql}) live
      $| ON live.id=runtime.attempt_id AND live.execution_id=runtime.execution_id AND live.authorized
      $|LEFT JOIN pipeline_artifact art ON art.id=cap.artifact_id AND art.repository_id=live.repository_id
      $| AND art.state<>'deleted' AND art.expires_ms>?1
      $|LEFT JOIN pipeline_artifact_location loc ON loc.artifact_id=art.id
      $|LEFT JOIN pipeline_artifact_block old ON old.artifact_id=art.id AND old.block_id=?5
      $|LEFT JOIN pipeline_cache cache ON cache.artifact_id=art.id AND cache.state<>'deleted'
      $|LEFT JOIN pipeline_cache_scope scopes ON scopes.run_id=live.run_id
      $|WHERE cap.token_hash=?2 AND cap.artifact_id=?3 AND cap.operation=?4
      $| AND cap.expires_ms>?1 AND runtime.expires_ms>?1
    ),
    params=[now, @identity.hash_token(sig), id, operation, block],
  )
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="artifact capability expired or invalid")
  }
  guard (row.get_name("id") : Int64?) is Some(_) &&
    (
      operation == "read" ||
      (row.get_name("attempt_id") : @ids.AttemptId) ==
      row.get_name("live_attempt_id")
    ) else {
    raise @domain.Forbidden(message="artifact capability scope mismatch")
  }
  if (row.get_name("kind") : String) == "cache" {
    guard (row.get_name("cache_scope") : String?) is Some(scope) &&
      (row.get_name("scope") : String?) is Some(_) else {
      raise @domain.Forbidden(message="cache scope mismatch")
    }
    let scopes = nonempty_cache_scopes(row)
    guard scopes.contains(scope) else {
      raise @domain.Forbidden(message="cache scope mismatch")
    }
    guard operation != "write" || scope == scopes[0] else {
      raise @domain.Forbidden(message="cache scope is read-only")
    }
  } else {
    guard (row.get_name("run_id") : @ids.RunId) == row.get_name("live_run_id") else {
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
  row : @database.DbRow,
) -> (Int64, Int64, Int64) {
  let cache = (row.get_name("kind") : String) == "cache"
  let filter = if cache {
    "a.kind='cache' AND a.repository_id=?2"
  } else {
    "a.kind='artifact' AND a.run_id=?2"
  }
  let scope : Int64 = row.get_name(
    if cache {
      "repository_id"
    } else {
      "run_id"
    },
  )
  let usage = tx.query_one(
    (
      #|SELECT COALESCE(SUM(b.size),0) AS total,
      #| COALESCE(SUM(b.size) FILTER (WHERE b.artifact_id=?1),0) AS own,
      #| COUNT(*) FILTER (WHERE b.artifact_id=?1) AS count
      #|FROM pipeline_artifact_block b JOIN pipeline_artifact a ON a.id=b.artifact_id
    ) +
    " WHERE " +
    filter,
    params=[(row.get_name("id") : Int64), scope],
  )
  (usage.get_name("total"), usage.get_name("own"), usage.get_name("count"))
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
      let cache = (row.get_name("kind") : String) == "cache"
      guard cache || bytes.length() <= maximum_artifact_block_bytes else {
        raise @domain.BadRequest(message="block size exceeded")
      }
      let state : String = row.get_name("state")
      if cache &&
        ["uploaded", "ready"].contains(state) &&
        (row.get_name("old_size") : Int64) == size &&
        (row.get_name("old_digest") : String?) == Some(digest) {
        return None
      }
      guard state == "pending" else {
        raise @runtime.Conflict("artifact already committed")
      }
      let evicted = cache && make_cache_space(tx, row, size)
      let key : String = row.get_name("storage_key")
      let location : String = row.get_name("storage_location")
      reserve_blob(tx, location, key + "/" + file, now)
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
      guard (row.get_name("state") : String) == "pending" &&
        (row.get_name("storage_location") : String) == location &&
        (row.get_name("storage_key") : String) == key else {
        raise @runtime.Conflict("artifact already committed")
      }
      let (total, own, count) = block_usage(tx, row)
      let old_file : String? = row.get_name("old_file")
      let delta = size - (row.get_name("old_size") : Int64)
      let is_cache = (row.get_name("kind") : String) == "cache"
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
      ignore(
        tx.execute(
          "INSERT INTO pipeline_artifact_block(artifact_id,block_id,file_key,size,digest) VALUES(?,?,?,?,?) ON CONFLICT(artifact_id,block_id) DO UPDATE SET file_key=excluded.file_key,size=excluded.size,digest=excluded.digest",
          params=[id, block, file, bytes.length().to_int64(), digest],
        ),
      )
      release_blob(tx, location, filename)
      if old_file is Some(old) {
        reserve_blob(tx, location, key + "/" + old, (self.clock)())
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
        let is_cache = (row.get_name("kind") : String) == "cache"
        guard !is_cache || blocks.length() <= 64 else {
          raise @domain.BadRequest(message="cache block count exceeded")
        }
        let byte_limit = if is_cache {
          maximum_cache_bytes
        } else {
          maximum_artifact_bytes
        }
        let state : String = row.get_name("state")
        if ["uploaded", "ready"].contains(state) &&
          (row.get_name("block_order") : String) == order {
          return None
        }
        guard state == "pending" else {
          raise @runtime.Conflict("artifact commit already started")
        }
        let staged : Map[String, @database.DbRow] = Map([])
        for
          entry in tx.query_all(
            "SELECT block_id,file_key,size,digest FROM pipeline_artifact_block WHERE artifact_id=?",
            params=[id],
          ) {
          staged[entry.get_name("block_id")] = entry
        }
        let files = [
          for block in blocks => {
            guard staged.get(block) is Some(entry) else {
              raise @domain.BadRequest(message="artifact block missing")
            }
            (
              {
                key: (row.get_name("storage_key") : String) +
                "/" +
                (entry.get_name("file_key") : String),
                size: entry.get_name("size"),
                digest: entry.get_name("digest"),
              } : @storage.Part)
          }
        ]
        ignore(
          tx.execute(
            "UPDATE pipeline_artifact SET state='assembling',generation=?,block_order=? WHERE id=? AND state='pending'",
            params=[generation, order, id],
          ),
        )
        let key : String = row.get_name("storage_key")
        let location : String = row.get_name("storage_location")
        reserve_blob(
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
        ignore(
          client.execute(
            "UPDATE pipeline_artifact SET state='pending' WHERE id=? AND state='assembling' AND generation=?",
            params=[id, generation],
          ),
        )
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
      guard tx.execute(
          "UPDATE pipeline_artifact SET state='uploaded',size=?,digest=? WHERE id=? AND generation=? AND state='assembling'",
          params=[total, digest, id, generation],
        ) ==
        1 else {
        raise @runtime.Conflict("artifact commit superseded")
      }
      release_blob(tx, location, output_path)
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
      guard (row.get_name("state") : String) == "ready" else {
        raise @domain.NotFound(message="artifact not finalized")
      }
      {
        id,
        store: self.blob_store(root, row.get_name("storage_location")),
        downloads: self.downloads,
        key: (row.get_name("storage_key") : String) +
        "/archive-" +
        (row.get_name("generation") : String),
        size: row.get_name("size"),
        digest: row.get_name("digest"),
      }
    })
  })
}

///|
pub async fn Service::cleanup_artifacts(self : Service, root : String) -> Unit {
  let now = (self.clock)()
  let mut complete = true
  let rows = self.pool.with_client(client => {
    ignore(
      client.execute(
        "UPDATE pipeline_artifact SET state='deleted' WHERE expires_ms<=? OR (state IN ('pending','assembling','uploaded') AND created_ms<? AND EXISTS(SELECT 1 FROM pipeline_job_attempt a WHERE a.id=attempt_id AND a.status='completed'))",
        params=[now, now - 3600000L],
      ),
    )
    ignore(
      client.execute(
        "UPDATE pipeline_cache SET state='deleted' WHERE artifact_id IN (SELECT id FROM pipeline_artifact WHERE state='deleted')",
      ),
    )
    client.query_all(
      "SELECT a.id,a.storage_key,COALESCE(l.location,'legacy-fs') AS location FROM pipeline_artifact a LEFT JOIN pipeline_artifact_location l ON l.artifact_id=a.id LEFT JOIN pipeline_blob_garbage g ON g.location=COALESCE(l.location,'legacy-fs') AND g.key=a.storage_key AND g.kind='namespace' WHERE a.state='deleted' AND (g.not_before_ms IS NULL OR g.not_before_ms<=?) ORDER BY COALESCE(g.not_before_ms,0),a.id LIMIT 100",
      params=[now],
    )
  })
  for row in rows {
    let id : Int64 = row.get_name("id")
    let key : String = row.get_name("storage_key")
    let location : String = row.get_name("location")
    try {
      self.blob_store(root, location).remove_namespace(key)
      self.pool.with_client(client => {
        client.with_transaction(tx => {
          ignore(
            tx.execute(
              "DELETE FROM pipeline_artifact WHERE id=? AND state='deleted'",
              params=[id],
            ),
          )
          ignore(
            tx.execute(
              "DELETE FROM pipeline_blob_garbage WHERE location=? AND key=? AND kind='namespace'",
              params=[location, key],
            ),
          )
        })
      })
    } catch {
      _ => {
        complete = false
        self.pool.with_client(client => {
          client.with_transaction(tx => {
            defer_blob_cleanup(tx, location, key, "namespace", (self.clock)())
          })
        })
      }
    }
  }
  self.pool.with_client(client => {
    ignore(
      client.execute(
        "DELETE FROM pipeline_artifact_runtime WHERE expires_ms<=?",
        params=[now],
      ),
    )
    ignore(
      client.execute(
        "DELETE FROM pipeline_oidc_runtime WHERE expires_ms<=? AND NOT EXISTS (SELECT 1 FROM pipeline_job_attempt a WHERE a.id=pipeline_oidc_runtime.attempt_id AND a.status IN ('leased','running'))",
        params=[now],
      ),
    )
  })
  if !self.cleanup_blob_garbage(root) {
    complete = false
  }
  let legacy = self.blob_store(root, "legacy-fs")
  let mut removed = 0
  legacy.visit_filesystem_namespaces(key => {
    let exists = self.pool.with_client(client => {
      client.query_opt(
        "SELECT id FROM pipeline_artifact WHERE storage_key=? UNION SELECT 1 FROM pipeline_blob_garbage WHERE key=? AND kind='namespace'",
        params=[key, key],
      )
      is Some(_)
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
    let row = client.query_opt(
      "SELECT a.*, COALESCE(l.location,'legacy-fs') AS storage_location FROM pipeline_artifact a JOIN pipeline_current_run r ON r.id=a.run_id LEFT JOIN pipeline_artifact_location l ON l.artifact_id=a.id WHERE a.id=? AND a.run_id=? AND a.repository_id=? AND a.kind='artifact' AND a.state='ready' AND a.expires_ms>?",
      params=[id, run_id, scope.id, (self.clock)()],
    )
    guard row is Some(row) else {
      raise @domain.NotFound(message="artifact not found")
    }
    {
      id,
      store: self.blob_store(root, row.get_name("storage_location")),
      downloads: self.downloads,
      key: (row.get_name("storage_key") : String) +
      "/archive-" +
      (row.get_name("generation") : String),
      size: row.get_name("size"),
      digest: row.get_name("digest"),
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
      if (row.get_name("kind") : String) == "cache" {
        134217728
      } else {
        maximum_artifact_block_bytes
      }
    })
  })
}
