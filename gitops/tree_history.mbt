///|
pub struct PathCommit {
  hash : String
  subject : String
  date : String
}

///|
let tree_history_concurrency = 4

///|
/// Shared by directory requests within one application.
pub struct TreeHistory {
  priv slots : @async.Semaphore
}

///|
pub fn TreeHistory::new() -> TreeHistory {
  { slots: @async.Semaphore(tree_history_concurrency), }
}

///|
async fn latest_path_commit(
  git_dir : String,
  sha : String,
  path : String,
) -> PathCommit? {
  let bytes = bounded_process(
    "git",
    git_args(git_dir, [
      "--literal-pathspecs", "log", "-1", "-z", "--no-patch", "--no-notes", "--no-show-signature",
      "--no-decorate", "--no-color", "--encoding=UTF-8", "--format=%H%x00%cI%x00%s",
      sha, "--", path,
    ]),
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
  let jobs = entries.iter2()
  ignore(
    @async.with_timeout_opt(2000, () => {
      @async.with_task_group(group => {
        for _ in 0..<tree_history_concurrency.min(entries.length()) {
          group.spawn_bg(() => {
            for index, entry in jobs {
              if !entry.path_is_utf8 {
                continue
              }
              self.slots.acquire()
              defer self.slots.release()
              let path = if directory.is_empty() {
                entry.name
              } else {
                "\{directory}/\{entry.name}"
              }
              commits[index] = latest_path_commit(git_dir, sha, path)
            }
          })
        }
      })
    }),
  )
  commits
}
