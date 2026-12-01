///|
pub struct PathCommit {
  hash : String
  subject : String
  date : String
}

///|
let tree_history_concurrency = 4

///|
let tree_history_cache_limit : Int32 = 8 * 1024 * 1024

///|
/// Shared by directory requests within one application.
pub struct TreeHistory {
  priv slots : @async.Semaphore
  priv cache : Map[(String, String, String), (PathCommit, Int32)]
  priv mut cache_bytes : Int32
}

///|
pub fn TreeHistory::new() -> TreeHistory {
  {
    slots: @async.Semaphore(tree_history_concurrency),
    cache: {},
    cache_bytes: 0,
  }
}

///|
fn TreeHistory::remember(
  self : TreeHistory,
  key : (String, String, String),
  commit : PathCommit,
) -> Unit {
  let (git_dir, sha, path) = key
  let size = 256 +
    2 *
    (
      git_dir.length() +
      sha.length() +
      path.length() +
      commit.hash.length() +
      commit.subject.length() +
      commit.date.length()
    )
  guard size <= tree_history_cache_limit && !self.cache.contains(key) else {
    return
  }
  while self.cache_bytes + size > tree_history_cache_limit {
    let (oldest, (_, old_size)) = self.cache.iter().next().unwrap()
    self.cache.remove(oldest)
    self.cache_bytes -= old_size
  }
  self.cache[key] = (commit, size)
  self.cache_bytes += size
}

///|
async fn latest_path_commit(
  git_dir : String,
  sha : String,
  path : String,
) -> PathCommit? {
  let bytes = bounded_process(
    "git",
    git_args(
      git_dir,
      [
        "--literal-pathspecs",
        "log",
        "-1",
        "-z",
        "--no-patch",
        "--no-notes",
        "--no-show-signature",
        "--no-decorate",
        "--no-color",
        "--encoding=UTF-8",
        "--format=%H%x00%cI%x00%s",
        sha,
        "--",
        ..if path.is_empty() {
          []
        } else {
          [path]
        },
      ],
    ),
    "",
    2097152,
  ) catch {
    _ => return None
  }
  let fields = @utf8.decode_lossy(bytes).split("\u{0}").collect()
  if fields is [hash, date, subject, ""] &&
    valid_commit_sha(hash.to_owned()) &&
    !date.is_empty() {
    Some({
      hash: hash.to_owned(),
      subject: subject.to_owned(),
      date: date.to_owned(),
    })
  } else {
    None
  }
}

///|
async fn changed_tree_entries(
  git_dir : String,
  sha : String,
  prefix : String,
) -> Set[String]? {
  let bytes = bounded_process(
    "git",
    git_args(
      git_dir,
      [
        "--literal-pathspecs",
        "diff-tree",
        "--root",
        "--no-commit-id",
        "--no-renames",
        "--name-only",
        "-r",
        "-z",
        sha,
        "--",
        ..if prefix.is_empty() {
          []
        } else {
          [prefix]
        },
      ],
    ),
    "",
    2097152,
  ) catch {
    _ => return None
  }
  let paths : Set[String] = Set([])
  let mut start = 0
  for index, byte in bytes {
    if byte != 0 {
      continue
    }
    let record = bytes[start:index]
    start = index + 1
    let path = @utf8.decode(record) catch { _ => continue }
    guard path.has_prefix(prefix) else { continue }
    let name = path[prefix.length():]
    paths.insert(
      if name.find("/") is Some(slash) {
        name[:slash].to_owned()
      } else {
        name.to_owned()
      },
    )
  }
  Some(paths)
}

///|
// A linear prefix can be compared in batches. At the first merge, leave
// unresolved paths to git log so its path-specific parent selection applies.
async fn linear_tree_history(git_dir : String, sha : String) -> Array[String] {
  let bytes = bounded_process(
    "git",
    git_args(git_dir, [
      "rev-list", "--first-parent", "--parents", "--max-count=16", sha, "--",
    ]),
    "",
    4096,
  ) catch {
    _ => return []
  }
  let commits : Array[String] = []
  for line in @domain.split_lines(@utf8.decode_lossy(bytes)) {
    guard line.split(" ").collect() is ([commit] | [commit, _]) else { break }
    let commit = commit.to_owned()
    guard valid_commit_sha(commit) else { break }
    commits.push(commit)
  }
  commits
}

///|
/// Collect history in entry order from a pinned commit. The request's deadline
/// includes time waiting for a shared slot. Cancellation reaps the Git processes
/// before releasing their slots and returning the completed rows.
pub async fn TreeHistory::latest(
  self : TreeHistory,
  git_dir : String,
  sha : String,
  directory : String,
  entries : Array[TreeEntry],
) -> Array[PathCommit?] {
  let commits = Array::make(entries.length(), None)
  guard valid_commit_sha(sha) && !entries.is_empty() else { return commits }
  let prefix = if directory.is_empty() { "" } else { directory + "/" }
  let misses = []
  for index, entry in entries {
    guard entry.path_is_utf8 else { continue }
    let path = prefix + entry.name
    if self.cache.get((git_dir, sha, path)) is Some((commit, _)) {
      commits[index] = Some(commit)
    } else {
      misses.push((index, entry.name, path))
    }
  }
  guard !misses.is_empty() else { return commits }
  ignore(
    @async.with_timeout_opt(2000, () => {
      if misses.length() > 1 {
        self.slots.acquire()
        defer self.slots.release()
        let mut remaining = misses.length()
        for candidate in linear_tree_history(git_dir, sha) {
          guard changed_tree_entries(git_dir, candidate, prefix)
            is Some(changed) else {
            break
          }
          if changed.is_empty() {
            continue
          }
          guard latest_path_commit(git_dir, candidate, "") is Some(commit) else {
            break
          }
          for (index, name, path) in misses {
            if commits[index] is None && changed.contains(name) {
              commits[index] = Some(commit)
              self.remember((git_dir, sha, path), commit)
              remaining -= 1
            }
          }
          if remaining == 0 {
            return
          }
        }
      }
      let jobs = misses.iter()
      @async.with_task_group(group => {
        for _ in 0..<tree_history_concurrency.min(misses.length()) {
          group.spawn_bg(() => {
            for (index, _, path) in jobs {
              guard commits[index] is None else { continue }
              self.slots.acquire()
              defer self.slots.release()
              let key = (git_dir, sha, path)
              if self.cache.get(key) is Some((commit, _)) {
                commits[index] = Some(commit)
              } else if latest_path_commit(git_dir, sha, path) is Some(commit) {
                commits[index] = Some(commit)
                self.remember(key, commit)
              }
            }
          })
        }
      })
    }),
  )
  commits
}
