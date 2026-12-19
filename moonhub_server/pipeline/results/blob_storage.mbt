///|
async fn Service::capture_storage_location(
  self : Service,
  tx : @database.DbTransaction,
  id : Int64,
  cache : Bool,
) -> Unit {
  if self.storage is Some(config) {
    @queries.capture_storage_location(
      tx,
      id,
      if cache {
        config.caches
      } else {
        config.artifacts
      },
    )
  }
}

///|
fn Service::blob_store(
  self : Service,
  root : String,
  location : String,
) -> @storage.Store raise {
  if self.storage is Some(config) {
    config.resolve(location, legacy_root=root + "/.pipeline-artifacts")
  } else {
    @storage.resolve(location, legacy_root=root + "/.pipeline-artifacts")
  }
}

///|
pub async fn ArtifactBlob::with_reader(
  self : ArtifactBlob,
  consume : async (@storage.Reader) -> Unit,
) -> Unit {
  @async.with_timeout(30000, () => self.downloads.acquire())
  defer self.downloads.release()
  self.store.with_reader(self.key, self.size, consume)
}

///|
async fn Service::cleanup_blob_garbage(self : Service, root : String) -> Bool {
  let mut complete = true
  let now = (self.clock)()
  let rows = self.pool.with_client(client => {
    @queries.due_blob_cleanup(client, now)
  })
  for (location, key, kind) in rows {
    try {
      let store = self.blob_store(root, location)
      // Leave the intent intact on failure. The next sweep retries remote deletion.
      if kind == "namespace" {
        store.remove_namespace(key)
      } else {
        store.remove(key)
      }
      self.pool.with_client(client => {
        @queries.finish_blob_cleanup(client, location, key, kind)
      })
    } catch {
      _ => {
        complete = false
        self.pool.with_client(client => {
          client.with_transaction(tx => {
            @queries.defer_blob_cleanup(tx, location, key, kind, (self.clock)())
          })
        })
      }
    }
  }
  complete
}
