///|
pub struct PathCommit {
  hash : String
  subject : String
  date : String
}

///|
pub(all) enum PathHistory {
  Pending
  NoHistory
  Found(PathCommit)
}

///|
priv struct LinearHistoryEntry {
  commit : PathCommit
  parent : String
  changed : Set[String]
}

///|
let path_log_args : ReadOnlyArray[String] = [
  "--literal-pathspecs", "log", "-z", "--no-notes", "--no-show-signature", "--no-decorate",
  "--no-color", "--encoding=UTF-8",
]

///|
async fn latest_path_commit(
  git_dir : String,
  sha : String,
  path : String,
) -> PathCommit? {
  let bytes = browse_git(
    git_dir,
    [..path_log_args, "-1", "--format=%H%x00%cI%x00%s", sha, "--", path],
    2097152,
  )
  if bytes.is_empty() {
    return None
  }
  guard @utf8.decode_lossy(bytes).split("\u{0}").collect()
    is [hash, date, subject, ""] &&
    valid_commit_sha(hash.to_owned()) &&
    !date.is_empty() else {
    raise InternalFailure(details="invalid Git path history")
  }
  Some({
    hash: hash.to_owned(),
    subject: subject.to_owned(),
    date: date.to_owned(),
  })
}

///|
// Stop before a merge so Git can choose the parent for each unresolved path.
// Raw diff records distinguish commit headers from paths that look like hashes.
async fn linear_tree_history(
  git_dir : String,
  sha : String,
  directory : String,
) -> Array[LinearHistoryEntry] {
  let metadata = browse_git(
    git_dir,
    [
      ..path_log_args, "--first-parent", "-16", "--format=%H%x00%P%x00%cI%x00%s",
      sha, "--",
    ],
    2097152,
  )
  let fields = @utf8.decode_lossy(metadata).split("\u{0}").collect()
  let changes : Map[String, Set[String]] = Map([])
  let commits : Array[LinearHistoryEntry] = []
  let input = StringBuilder()
  for index = 0; index + 3 < fields.length(); index = index + 4 {
    let hash = fields[index].to_owned()
    let parent = fields[index + 1].to_owned()
    guard valid_commit_sha(hash) &&
      (parent.is_empty() || valid_commit_sha(parent)) else {
      break
    }
    let changed = Set([])
    changes[hash] = changed
    commits.push({
      commit: {
        hash,
        date: fields[index + 2].to_owned(),
        subject: fields[index + 3].to_owned(),
      },
      parent,
      changed,
    })
    input.write_string(hash + "\n")
  }
  guard !commits.is_empty() else { return commits }
  let diff = browse_git(
    git_dir,
    [
      "--literal-pathspecs",
      "diff-tree",
      "--stdin",
      "--root",
      "-r",
      "-z",
      "--raw",
      "--no-renames",
      "--no-ext-diff",
      "--",
      ..if directory.is_empty() {
        []
      } else {
        [directory]
      },
    ],
    4194304,
    input=input.to_string(),
  )
  let prefix = if directory.is_empty() { "" } else { directory + "/" }
  let mut start = 0
  let mut path_next = false
  let mut changed : Set[String]? = None
  for index, byte in diff {
    guard byte == 0 else { continue }
    let record = diff[start:index]
    start = index + 1
    if path_next {
      path_next = false
      let path = @utf8.decode(record) catch { _ => continue }
      guard changed is Some(paths) && path.has_prefix(prefix) else { continue }
      let name = path[prefix.length():]
      paths.insert(
        if name.find("/") is Some(slash) {
          name[:slash].to_owned()
        } else {
          name.to_owned()
        },
      )
    } else if record.has_prefix(b":") && changed is Some(_) {
      path_next = true
    } else {
      changed = changes.get(@utf8.decode_lossy(record))
      guard changed is Some(_) else {
        raise InternalFailure(details="invalid Git tree changes")
      }
    }
  }
  guard !path_next && start == diff.length() else {
    raise InternalFailure(details="incomplete Git tree changes")
  }
  commits
}

///|
pub fn TreeHistory::cached_history(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  sha : String,
  path : String,
) -> PathHistory {
  match self.cached(HistoryPath(repo_id, sha, path)) {
    Some(PathHistory(Some(commit))) => Found(commit)
    Some(PathHistory(None)) => NoHistory
    _ => Pending
  }
}

///|
fn TreeHistory::history_from_linear(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  name : String,
  path : String,
  linear : Array[LinearHistoryEntry],
) -> PathHistory {
  for item in linear {
    if item.changed.contains(name) {
      return Found(item.commit)
    }
    if item.parent.is_empty() {
      return NoHistory
    }
    let inherited = self.cached_history(repo_id, item.parent, path)
    if inherited is Found(_) || inherited is NoHistory {
      return inherited
    }
  }
  Pending
}

///|
/// Resolve the requested directory rows. Pending means the Git query can be
/// retried. An empty, successful Git result is cached as NoHistory.
pub async fn TreeHistory::history(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  git_dir : String,
  sha : String,
  directory : String,
  entries : Array[TreeEntry],
) -> Array[PathHistory] {
  let prefix = if directory.is_empty() { "" } else { directory + "/" }
  let results = entries.map(entry => {
    if entry.path_is_utf8 {
      self.cached_history(repo_id, sha, prefix + entry.name)
    } else {
      NoHistory
    }
  })
  guard results.any(result => result is Pending) else { return results }
  ignore(
    @async.with_timeout_opt(8000, () => {
      let batch = self.browse_query(
        HistoryBatch(repo_id, sha, directory),
        deferred=true,
        () => LinearHistory(linear_tree_history(git_dir, sha, directory)),
      ) catch {
        err => {
          if @async.is_being_cancelled() {
            raise err
          }
          LinearHistory([])
        }
      }
      guard batch is LinearHistory(linear) else {
        abort("invalid history batch cache value")
      }
      let pending = []
      for index, result in results {
        if result is Pending {
          pending.push(index)
        }
      }
      let jobs = pending.iter()
      @async.with_task_group(group => {
        for _ in 0..<pending.length().min(4) {
          group.spawn_bg(() => {
            for index in jobs {
              let name = entries[index].name
              let path = prefix + name
              results[index] = match
                self.history_from_linear(repo_id, name, path, linear) {
                Found(commit) => {
                  self.remember(
                    HistoryPath(repo_id, sha, path),
                    PathHistory(Some(commit)),
                  )
                  Found(commit)
                }
                NoHistory => {
                  self.remember(
                    HistoryPath(repo_id, sha, path),
                    PathHistory(None),
                  )
                  NoHistory
                }
                Pending => {
                  let value = self.browse_query(
                    HistoryPath(repo_id, sha, path),
                    deferred=true,
                    () => PathHistory(latest_path_commit(git_dir, sha, path)),
                  ) catch {
                    _ => {
                      if @async.is_being_cancelled() {
                        return
                      }
                      continue
                    }
                  }
                  match value {
                    PathHistory(Some(commit)) => Found(commit)
                    PathHistory(None) => NoHistory
                    _ => abort("invalid path history cache value")
                  }
                }
              }
            }
          })
        }
      })
    }),
  )
  results
}
