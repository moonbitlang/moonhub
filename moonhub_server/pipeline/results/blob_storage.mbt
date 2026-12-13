///|
async fn Service::capture_storage_location(
  self : Service,
  tx : @database.DbTransaction,
  id : Int64,
  cache : Bool,
) -> Unit {
  if self.storage is Some(config) {
    ignore(
      tx.execute(
        "INSERT INTO pipeline_artifact_location(artifact_id,location) VALUES(?,?)",
        params=[id, if cache { config.caches } else { config.artifacts }],
      ),
    )
  }
}

///|
async fn blob_location(tx : @database.DbReadSnapshot, id : Int64) -> String {
  tx
  .query_opt(
    "SELECT location FROM pipeline_artifact_location WHERE artifact_id=?",
    params=[id],
  )
  .map(row => (row.get_name("location") : String))
  .unwrap_or("legacy-fs")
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
async fn reserve_blob(
  tx : @database.DbTransaction,
  location : String,
  key : String,
  now : Int64,
) -> Unit {
  // Register before remote I/O. Linking the object and removing its recovery
  // intent happen in one transaction. A killed upload cannot create an orphan.
  ignore(
    tx.execute(
      "INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms) VALUES(?,?,'object',?) ON CONFLICT(location,key,kind) DO UPDATE SET not_before_ms=excluded.not_before_ms",
      params=[location, key, now + 3600000L],
    ),
  )
}

///|
async fn release_blob(
  tx : @database.DbTransaction,
  location : String,
  key : String,
) -> Unit {
  ignore(
    tx.execute(
      "DELETE FROM pipeline_blob_garbage WHERE location=? AND key=? AND kind='object'",
      params=[location, key],
    ),
  )
}

///|
async fn defer_blob_cleanup(
  tx : @database.DbTransaction,
  location : String,
  key : String,
  kind : String,
  now : Int64,
) -> Unit {
  // Move failed work behind untried work in later batches. Preserve any longer
  // upload/cascade grace period already recorded by a concurrent operation.
  ignore(
    tx.execute(
      "INSERT INTO pipeline_blob_garbage(location,key,kind,not_before_ms) VALUES(?,?,?,?) ON CONFLICT(location,key,kind) DO UPDATE SET not_before_ms=MAX(pipeline_blob_garbage.not_before_ms,excluded.not_before_ms)",
      params=[location, key, kind, now + 60000L],
    ),
  )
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
    client.query_all(
      "SELECT location,key,kind FROM pipeline_blob_garbage WHERE not_before_ms<=? ORDER BY not_before_ms LIMIT 100",
      params=[now],
    )
  })
  for row in rows {
    let location : String = row.get_name("location")
    let key : String = row.get_name("key")
    let kind : String = row.get_name("kind")
    try {
      let store = self.blob_store(root, location)
      // Leave the intent intact on failure. The next sweep retries remote deletion.
      if kind == "namespace" {
        store.remove_namespace(key)
      } else {
        store.remove(key)
      }
      self.pool.with_client(client => {
        ignore(
          client.execute(
            "DELETE FROM pipeline_blob_garbage WHERE location=? AND key=? AND kind=?",
            params=[location, key, kind],
          ),
        )
      })
    } catch {
      _ => {
        complete = false
        self.pool.with_client(client => {
          client.with_transaction(tx => {
            defer_blob_cleanup(tx, location, key, kind, (self.clock)())
          })
        })
      }
    }
  }
  complete
}
