///|
#derive(Eq, Hash)
priv enum BrowseKey {
  BrowseRefs(String, String)
  CommitList(String, String)
  BranchTips(@domain.RepositoryId)
  Commit(@domain.RepositoryId, String)
  CommitDetailKey(@domain.RepositoryId, String)
  CommitParentKey(@domain.RepositoryId, String)
  Count(@domain.RepositoryId, String)
  Directory(@domain.RepositoryId, String)
  FileIndex(@domain.RepositoryId, String)
  FileSearch(@domain.RepositoryId, String, String)
  Preview(@domain.RepositoryId, String, Int32, Int32?)
  HistoryBatch(@domain.RepositoryId, String, String)
  HistoryPath(@domain.RepositoryId, String, String)
}

///|
priv enum BrowseValue {
  Refs(BrowseRefIndex)
  Commits(Array[CommitInfo])
  Tips(BranchSnapshot)
  Summary(BrowseCommit)
  CommitMeta(CachedCommitMeta)
  CommitParent(String?)
  CommitCount(Int64)
  Entries(Array[TreeEntry])
  Files(Array[String], Bool)
  Text(String?)
  LinearHistory(Array[LinearHistoryEntry])
  PathHistory(PathCommit?)
}

///|
priv struct BrowseFlight {
  mut waiters : Int32
  mut finished : Bool
  cleaned : @async.Semaphore
}

///|
let browse_cache_limit : Int32 = 32 * 1024 * 1024

///|
/// Application-scoped cache and admission for pinned repository browsing.
struct TreeHistory {
  front_slots : @async.Semaphore
  slots : @async.Semaphore
  mut cache : Map[BrowseKey, (BrowseValue, Int32)]
  browse_refs_key : Map[String, String]
  inflight : Map[BrowseKey, (BrowseFlight, @async.Lazy[BrowseValue])]
  mut cache_bytes : Int32
  mut cache_peak_entries : Int32
}

///|
pub fn TreeHistory::new() -> TreeHistory {
  {
    front_slots: @async.Semaphore(4),
    slots: @async.Semaphore(4),
    cache: Map([]),
    browse_refs_key: Map([]),
    inflight: Map([]),
    cache_bytes: 0,
    cache_peak_entries: 0,
  }
}

///|
fn browse_string_bytes(value : String) -> Int32 {
  32 + 2 * value.length()
}

///|
fn PathCommit::retained_bytes(self : PathCommit) -> Int32 {
  64 +
  browse_string_bytes(self.hash) +
  browse_string_bytes(self.subject) +
  browse_string_bytes(self.date)
}

///|
fn BrowseKey::retained_bytes(self : BrowseKey) -> Int32 {
  // Includes the key, value wrapper, map buckets and linked entry overhead.
  256 +
  (match self {
    BrowseRefs(dir, fingerprint) =>
      browse_string_bytes(dir) + browse_string_bytes(fingerprint)
    CommitList(dir, sha) => browse_string_bytes(dir) + browse_string_bytes(sha)
    BranchTips(_) => 0
    Commit(_, oid)
    | CommitDetailKey(_, oid)
    | CommitParentKey(_, oid)
    | Count(_, oid)
    | Directory(_, oid)
    | FileIndex(_, oid)
    | Preview(_, oid, _, _) => browse_string_bytes(oid)
    FileSearch(_, tree, needle) =>
      browse_string_bytes(tree) + browse_string_bytes(needle)
    HistoryBatch(_, sha, path) | HistoryPath(_, sha, path) =>
      browse_string_bytes(sha) + browse_string_bytes(path)
  })
}

///|
fn BrowseValue::retained_bytes(self : BrowseValue) -> Int32 {
  match self {
    Refs(index) => index.bytes
    Commits(items) =>
      items.fold(init=64 + 8 * items.capacity(), (size, item) => {
        size +
        64 +
        browse_string_bytes(item.hash) +
        browse_string_bytes(item.author) +
        item.committer.map(browse_string_bytes).unwrap_or(0) +
        browse_string_bytes(item.subject) +
        browse_string_bytes(item.date)
      })
    Tips(snapshot) => snapshot.bytes
    Summary(item) =>
      64 +
      browse_string_bytes(item.commit.hash) +
      browse_string_bytes(item.commit.author) +
      item.commit.committer.map(browse_string_bytes).unwrap_or(0) +
      browse_string_bytes(item.commit.subject) +
      browse_string_bytes(item.commit.date) +
      browse_string_bytes(item.tree)
    CommitMeta(meta) => meta.bytes
    CommitParent(parent) => 32 + parent.map(browse_string_bytes).unwrap_or(0)
    CommitCount(_) | Text(None) | PathHistory(None) => 32
    Text(Some(text)) => browse_string_bytes(text)
    PathHistory(Some(item)) => item.retained_bytes()
    Entries(items) =>
      items.fold(init=64 + 8 * items.capacity(), (size, item) => {
        size +
        64 +
        browse_string_bytes(item.name) +
        browse_string_bytes(item.kind) +
        browse_string_bytes(item.object_id)
      })
    Files(items, _) =>
      items.fold(init=64 + 8 * items.capacity(), (size, item) => {
        size + browse_string_bytes(item)
      })
    LinearHistory(items) =>
      items.fold(init=64 + 8 * items.capacity(), (size, item) => {
        let paths = item.changed
          .iter()
          .fold(init=64, (total, path) => total + 64 + browse_string_bytes(path))
        size +
        item.commit.retained_bytes() +
        browse_string_bytes(item.parent) +
        paths
      })
  }
}

///|
fn TreeHistory::cached(self : TreeHistory, key : BrowseKey) -> BrowseValue? {
  guard self.cache.remove_and_get(key) is Some(entry) else { return None }
  if entry.0 is Tips(snapshot) && @async.now() >= snapshot.expires_at {
    self.cache_bytes -= entry.1
    return None
  }
  self.cache[key] = entry
  Some(entry.0)
}

///|
fn TreeHistory::remember(
  self : TreeHistory,
  key : BrowseKey,
  value : BrowseValue,
) -> Unit {
  let size = key.retained_bytes() + value.retained_bytes()
  guard size <= browse_cache_limit else { return }
  if key is BrowseRefs(dir, fingerprint) {
    if self.browse_refs_key.get(dir) is Some(prev) && prev != fingerprint {
      if self.cache.remove_and_get(BrowseRefs(dir, prev)) is Some((_, old_size)) {
        self.cache_bytes -= old_size
      }
    }
  }
  if self.cache.remove_and_get(key) is Some((_, old_size)) {
    self.cache_bytes -= old_size
  }
  while self.cache_bytes + size > browse_cache_limit {
    let (oldest, (_, old_size)) = self.cache.iter().next().unwrap()
    self.cache.remove(oldest)
    self.cache_bytes -= old_size
    if oldest is BrowseRefs(dir, prev) &&
      self.browse_refs_key.get(dir) == Some(prev) {
      self.browse_refs_key.remove(dir)
    }
  }
  self.cache[key] = (value, size)
  self.cache_bytes += size
  if key is BrowseRefs(dir, fingerprint) {
    self.browse_refs_key[dir] = fingerprint
  }
  let entries = self.cache.length()
  // Large previews can evict many small history rows at once. Release unused
  // map buckets so the per-entry index allowance covers the retained table.
  if self.cache_peak_entries > 4 * entries.max(4) {
    self.cache = Map(self.cache.to_array())
    self.cache_peak_entries = entries
  } else {
    self.cache_peak_entries = self.cache_peak_entries.max(entries)
  }
}

///|
// Each caller keeps its repository reader lock until this returns. Lazy cancels
// the worker when its last waiter leaves; wait for Git to be reaped before that
// caller can release the lock.
async fn TreeHistory::browse_query(
  self : TreeHistory,
  key : BrowseKey,
  deferred~ : Bool,
  load : async () -> BrowseValue,
) -> BrowseValue {
  if self.cached(key) is Some(value) {
    return value
  }
  let (state, result) = match self.inflight.get(key) {
    Some(flight) => flight
    None => {
      let state = {
        waiters: 0,
        finished: false,
        cleaned: @async.Semaphore(1, initial_value=0),
      }
      let slots = if deferred { self.slots } else { self.front_slots }
      let result = @async.Lazy(() => {
        defer {
          if state.waiters > 0 {
            self.inflight.remove(key)
          }
          state.finished = true
          state.cleaned.release()
        }
        let value = @async.with_timeout(5000, () => {
          slots.acquire()
          defer slots.release()
          load()
        })
        self.remember(key, value)
        value
      })
      self.inflight[key] = (state, result)
      (state, result)
    }
  }
  state.waiters += 1
  defer {
    state.waiters -= 1
    if state.waiters == 0 && !state.finished {
      self.inflight.remove(key)
      @async.protect_from_cancel(() => state.cleaned.acquire())
    }
  }
  result.wait()
}
