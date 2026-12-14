///|
pub struct CommitDetail {
  sha : String
  base_sha : String
  parents : Array[String]
  author : String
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
        "--format=format:%H%x00%P%x00%an%x00%aI%x00%B%x00",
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
  guard fields is [hash, parents, author, date, message, ..] && hash == sha else {
    raise missing
  }
  let parents = parents
    .split(" ")
    .filter(p => !p.is_empty())
    .map(p => p.to_owned())
    .collect()
  guard parents.all(valid_commit_sha) else { raise missing }
  let branches = @async.with_timeout(5000, () => {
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
    date: date.to_owned(),
    message: message.to_owned(),
    message_truncated: fields.length() == 5,
    branches,
    branches_truncated,
  }
}
