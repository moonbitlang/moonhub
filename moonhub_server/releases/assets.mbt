///|
fn Service::store(self : Service, location : String) -> @storage.Store raise {
  let root = self.root + "/.release-assets"
  if self.storage is Some(config) {
    config.resolve(location, legacy_root=root)
  } else {
    @storage.resolve(location, legacy_root=root)
  }
}

///|
fn Service::destination(self : Service) -> String {
  self.storage.map_or("legacy-fs", config => config.releases)
}

///|
fn asset_name(name : String) -> Unit raise {
  guard !name.is_empty() &&
    @utf8.encode(name).length() <= 240 &&
    name != "." &&
    name != ".." &&
    !name.contains("/") &&
    !name.contains("\\") &&
    name.iter().all(c => c.to_int() >= 32 && c.to_int() != 127) else {
    raise @domain.BadRequest(message="invalid release asset name")
  }
}

///|
pub async fn Service::upload(
  self : Service,
  access : Access,
  release_id : Int64,
  name : String,
  label : String,
  media_type : String,
  next : async () -> Bytes?,
) -> Asset {
  asset_name(name)
  validate_text(label, 1024)
  guard !media_type.is_empty() &&
    media_type.length() <= 120 &&
    media_type.iter().all(c => c.to_int() >= 32 && c.to_int() < 127) else {
    raise @domain.BadRequest(message="invalid asset content type")
  }
  ignore(self.authorize(access, true))
  let release = self.get(access, release_id)
  guard release.draft else {
    raise Conflict("published release assets are immutable")
  }
  let key = "release_" + @identity.random_hex(32)
  let location = self.destination()
  let store = self.store(location)
  let id = self.pool.with_client(c => {
    c.with_transaction(tx => {
      guard @queries.draft_matches(tx, release_id, release.revision) else {
        raise Conflict("release changed")
      }
      guard !@queries.asset_exists(tx, release_id, name) else {
        raise Conflict("asset name already exists")
      }
      guard @queries.asset_count(tx, release_id) < 100L else {
        raise @domain.BadRequest(message="release asset limit exceeded")
      }
      @queries.reserve_asset(
        tx,
        release_id,
        name,
        label,
        media_type,
        release.commit_sha,
        key,
        location,
        (self.clock)() + 1200000L,
      )
    })
  })
  let parts : Array[@storage.Part] = []
  let hash = @crypto.SHA256::new()
  let mut total = 0L
  let buffer : Array[Byte] = []
  let flush : async () -> Unit = () => {
    guard !buffer.is_empty() && parts.length() < 256 else {
      raise @domain.BadRequest(message="release asset exceeds 2 GiB")
    }
    let bytes = Bytes::from_array(buffer)
    let part = key + "/part-" + parts.length().to_string()
    store.put(part, bytes)
    parts.push({
      key: part,
      size: bytes.length().to_int64(),
      digest: @crypto.bytes_to_hex_string(@crypto.sha256(bytes)),
    })
    buffer.clear()
  }
  errdefer @async.protect_from_cancel(() => {
    self.pool.with_client(c => {
      @queries.abort_upload(c, id, (self.clock)() + 600000L)
    }) catch {
      _ => ()
    }
  })
  @async.with_timeout(600000, () => {
    while next() is Some(bytes) {
      ignore(self.authorize(access, true))
      total += bytes.length().to_int64()
      guard total <= 2147483648L else {
        raise @domain.BadRequest(message="release asset exceeds 2 GiB")
      }
      hash.update(bytes)
      for b in bytes {
        buffer.push(b)
        if buffer.length() == 8388608 {
          flush()
        }
      }
    }
    if !buffer.is_empty() {
      flush()
    }
    guard total > 0L else {
      raise @domain.BadRequest(message="release assets must not be empty")
    }
    let object = store.compose(key + "/archive", parts)
    let digest = "sha256:" + @crypto.bytes_to_hex_string(hash.finalize())
    guard object.size == total && object.digest == digest else {
      raise Conflict("release asset integrity mismatch")
    }
    ignore(self.authorize(access, true))
    self.pool.with_client(c => {
      c.with_transaction(tx => {
        guard @queries.draft_matches(tx, release_id, release.revision) else {
          raise Conflict("release changed during upload")
        }
        guard @queries.complete_upload(tx, id, total, digest, (self.clock)()) else {
          raise Conflict("asset upload expired")
        }
        for part in parts {
          @queries.enqueue_part_cleanup(tx, location, part.key, (self.clock)())
        }
      })
    })
  })
  self.get_asset(access, id)
}

///|
pub async fn Service::get_asset(
  self : Service,
  access : Access,
  id : Int64,
) -> Asset {
  let repo = self.authorize(access, false)
  let drafts = self.writer(access)
  guard self.pool.with_client(c => @queries.find_asset(c, repo, id, drafts))
    is Some(result) else {
    raise @domain.NotFound(message="release asset not found")
  }
  result
}

///|
pub async fn Service::delete_asset(
  self : Service,
  access : Access,
  id : Int64,
) -> Unit {
  ignore(self.authorize(access, true))
  let a = self.get_asset(access, id)
  self.pool.with_client(c => {
    c.with_transaction(tx => {
      guard @queries.is_draft(tx, a.release_id) else {
        raise Conflict("published release assets are immutable")
      }
      @queries.delete_asset(tx, id, (self.clock)() + 600000L)
    })
  })
}

///|
pub async fn Service::download(
  self : Service,
  access : Access,
  id : Int64,
  consume : async (Asset, @storage.Reader, async () -> Unit) -> Unit,
) -> Unit {
  let asset = self.get_asset(access, id)
  let authorize : async () -> Unit = () => ignore(self.get_asset(access, id))
  self
  .store(asset.location)
  .with_reader(asset.storage_key + "/archive", asset.size, reader => {
    authorize()
    consume(asset, reader, authorize)
  })
}

///|
pub async fn Service::cleanup(self : Service) -> Unit {
  let now = (self.clock)()
  self.pool.with_client(c => @queries.expire_pending_assets(c, now))
  let rows = self.pool.with_client(c => @queries.due_cleanup_tasks(c, now))
  for row in rows {
    let id : Int64 = row.id
    try {
      if row.object_only {
        self.store(row.location).remove(row.storage_key)
      } else {
        self.store(row.location).remove_namespace(row.storage_key)
      }
      self.pool.with_client(c => @queries.finish_cleanup(c, id))
    } catch {
      _ =>
        self.pool.with_client(c => @queries.retry_cleanup(c, id, now + 60000L))
    }
  }
}
