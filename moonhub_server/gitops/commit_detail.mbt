///|
pub struct CommitDetail {
  sha : String
  base_sha : String
  parents : Array[String]
  author : String
  committer : String?
  date : String
  message : String
  message_truncated : Bool
  branches : Array[String]
  branches_truncated : Bool
}

///|
/// Pin the commit before looking up its branch labels. A moving ref or a
/// failure to enumerate labels cannot change the comparison.
pub async fn TreeHistory::commit_detail(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  rev : String,
) -> CommitDetail {
  let missing = @domain.NotFound(message="commit not found")
  let (sha, raw) = @async.with_timeout(5000, () => {
    self.front_slots.acquire()
    defer self.front_slots.release()
    let sha = if valid_commit_sha(rev) {
      rev
    } else {
      let resolved = browse_git(
        dir,
        [
          "rev-parse",
          "--verify",
          "--quiet",
          "--end-of-options",
          rev + "^{commit}",
        ],
        128,
      )
      @utf8.decode(resolved).trim().to_owned()
    }
    guard valid_commit_sha(sha) else { raise missing }
    let raw = browse_git(
      dir,
      [
        "show",
        "--no-patch",
        "--no-color",
        "--no-notes",
        "--no-show-signature",
        "--encoding=UTF-8",
        "--format=format:%H%x00%P%x00%an%x00%ae%x00%cn%x00%ce%x00%aI%x00%B%x00",
        sha + "^{commit}",
        "--",
      ],
      2097152,
      keep_prefix=true,
    )
    (sha, raw)
  }) catch {
    DiffFailure(_) => raise missing
    err => raise err
  }
  // A final NUL distinguishes an exact fit from a truncated message.
  let truncated = !raw.has_suffix(b"\x00")
  let fields = decode_git_preview(raw, truncated).split("\u{0}").collect()
  guard fields
    is [
      hash,
      parents,
      author,
      email,
      committer,
      committer_email,
      date,
      message,
      ..,
    ] &&
    hash == sha else {
    raise missing
  }
  let parents = parents
    .split(" ")
    .filter(p => !p.is_empty())
    .map(p => p.to_owned())
    .collect()
  guard parents.all(valid_commit_sha) else { raise missing }
  let branches = @async.with_timeout(5000, () => {
    self.branch_labels(repo_id, dir, sha)
  }) catch {
    err if @async.is_being_cancelled() => raise err
    _ => []
  }
  let branches_truncated = branches.length() > 100
  if branches_truncated {
    ignore(branches.pop())
  }
  {
    sha,
    base_sha: comparison_base(sha, parents.get(0)),
    parents,
    author: author.to_owned(),
    committer: distinct_committer(author, email, committer, committer_email),
    date: date.to_owned(),
    message: message.to_owned(),
    message_truncated: fields.length() == 8,
    branches,
    branches_truncated,
  }
}

///|
priv struct BranchLabels {
  names : Array[String]
  // Negative when a name is malformed or the per-commit limit is exceeded.
  mut remaining : Int32
}

///|
priv struct BranchSnapshot {
  expires_at : Int64
  // None marks a repository too large to cache. Only that decision is shared.
  by_sha : Map[String, BranchLabels]?
  bytes : Int32
}

///|
async fn parse_branch_tips(raw : Bytes, expires_at : Int64) -> BranchSnapshot {
  let oversized : BranchSnapshot = { expires_at, by_sha: None, bytes: 64, }
  guard raw.length() <= 2 * 1024 * 1024 else { return oversized }
  let by_sha : Map[String, BranchLabels] = Map([])
  let mut size = 128
  let mut start = 0
  let mut records = 0
  let mut batch_start = 0
  while start < raw.length() {
    if records % 256 == 0 || start - batch_start >= 65536 {
      batch_start = start
      @async.sleep(0)
    }
    guard raw[start:].find(b"\n") is Some(length) else {
      raise DiffFailure("invalid branch record")
    }
    let line = raw[start:start + length]
    start += length + 1
    records += 1
    guard line.find(b"\x00") is Some(separator) else {
      raise DiffFailure("invalid branch record")
    }
    let sha = @utf8.decode(line[:separator])
    guard valid_commit_sha(sha) else { raise DiffFailure("invalid branch tip") }
    let group = match by_sha.get(sha) {
      Some(group) => group
      None => {
        let group = { names: [], remaining: 65536, }
        by_sha[sha] = group
        // Include map buckets, entry, group and the initial array allocation.
        size += 256 + browse_string_bytes(sha)
        group
      }
    }
    // Match --count=101 and the output limit of the per-commit query.
    // A bad name invalidates only this SHA, including its earlier labels.
    if group.names.length() < 101 && group.remaining >= 0 {
      let name = line[separator + 1:]
      group.remaining -= name.length() + 1
      if group.remaining >= 0 {
        try @utf8.decode(name) catch {
          _ => group.remaining = -1
        } noraise {
          label => {
            let capacity = group.names.capacity()
            group.names.push(label)
            size += browse_string_bytes(label) +
              8 * (group.names.capacity() - capacity)
          }
        }
      }
    }
    if size > 8 * 1024 * 1024 {
      return oversized
    }
  }
  { expires_at, by_sha: Some(by_sha), bytes: size, }
}

///|
async fn TreeHistory::branch_labels(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  sha : String,
) -> Array[String] {
  let value = self.browse_query(BranchTips(repo_id), deferred=false, () => {
    let expires_at = @async.now() + 5000L
    // One extra byte distinguishes an oversized snapshot from an exact fit.
    let raw = browse_git(
      dir,
      [
        "for-each-ref", "--sort=refname", "--format=%(objectname)%00%(refname:strip=2)",
        "refs/heads/",
      ],
      2 * 1024 * 1024 + 1,
      keep_prefix=true,
    )
    Tips(parse_branch_tips(raw, expires_at))
  })
  guard value is Tips(snapshot) else {
    raise DiffFailure("invalid branch cache entry")
  }
  if snapshot.by_sha is Some(groups) {
    guard groups.get(sha) is Some(group) && group.remaining >= 0 else {
      return []
    }
    return group.names.copy()
  }
  self.front_slots.acquire()
  defer self.front_slots.release()
  let output = browse_git(
    dir,
    [
      "for-each-ref",
      "--points-at=" + sha,
      "--count=101",
      "--format=%(refname:strip=2)",
      "refs/heads/",
    ],
    65536,
  )
  @utf8.decode(output)
  .split("\n")
  .filter(line => !line.is_empty())
  .map(line => line.to_owned())
  .collect()
}
