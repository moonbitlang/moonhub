///|
pub async fn resolve_content_commit(
  git_dir : String,
  revision : String?,
) -> String? {
  guard revision is Some(revision) else {
    return commit_at_ref(git_dir, "HEAD", object_mode=RawObjects)
  }
  if valid_commit_sha(revision) {
    guard commit_at_ref(git_dir, revision, object_mode=RawObjects) ==
      Some(revision) else {
      raise @domain.NotFound(message="repository revision not found")
    }
    let (code, containing) = merge_git_command(
      git_dir,
      RawObjects.args([
        "for-each-ref",
        "--count=1",
        "--format=%(objectname)",
        "--contains=" + revision,
        "refs/heads/",
        "refs/tags/",
      ]),
      limit=8192,
    )
    guard code == 0 else {
      raise InternalFailure(details="could not check commit reachability")
    }
    return if containing.is_empty() { None } else { Some(revision) }
  }
  if revision.has_prefix("refs/heads/") || revision.has_prefix("refs/tags/") {
    return commit_at_ref(git_dir, revision, object_mode=RawObjects)
  }
  if revision.has_prefix("refs/") {
    return None
  }
  if commit_at_ref(git_dir, "refs/heads/" + revision, object_mode=RawObjects)
    is Some(sha) {
    return Some(sha)
  }
  commit_at_ref(git_dir, "refs/tags/" + revision, object_mode=RawObjects)
}

///|
pub async fn content_branches(git_dir : String) -> Array[(String, String)] {
  let output = merge_git(git_dir, [
    "for-each-ref", "--sort=refname", "--format=%(objectname) %(refname:strip=2)",
    "refs/heads/",
  ])
  split_lines(output).filter_map(line => {
    line.split_once(" ").map(pair => (pair.1.to_owned(), pair.0.to_owned()))
  })
}

///|
pub async fn content_tree(
  git_dir : String,
  sha : String,
  path : String,
) -> Array[TreeEntry]? {
  let spec = if path.is_empty() { sha } else { "\{sha}:\{path}" }
  let (code, object_type) = merge_git_command(
    git_dir,
    RawObjects.args(["cat-file", "-t", spec]),
    limit=8192,
  )
  guard code == 0 && (object_type.trim() == "tree" || path.is_empty()) else {
    return None
  }
  let output = @async.with_timeout(5000, () => {
    bounded_process(
      "git",
      git_args(
        git_dir,
        ["ls-tree", "-z", "--full-tree", spec, "--"],
        object_mode=RawObjects,
      ),
      "",
      2097152,
    )
  }) catch {
    DiffFailure("output limit exceeded") =>
      raise Failure(message="directory listing exceeds the read limit")
    error => raise error
  }
  Some(parse_tree_entries(output).filter(entry => entry.path_is_utf8))
}

///|
pub async fn content_log(
  git_dir : String,
  sha : String,
  offset : Int64,
  count : Int32,
) -> Array[CommitInfo] {
  let output = merge_git(
    git_dir,
    RawObjects.args([
      "log",
      "--skip=\{offset}",
      "-n",
      count.to_string(),
      "--date=iso-strict",
      "--format=%H%x00%s%x00%an%x00%ad",
      "-z",
      sha,
      "--",
    ]),
  )
  let fields = output.split("\u{0}").collect()
  let commits = []
  for index in 0..<(fields.length() / 4) {
    commits.push({
      hash: fields[index * 4].to_owned(),
      subject: fields[index * 4 + 1].to_owned(),
      author: fields[index * 4 + 2].to_owned(),
      // The content API only requests the Git author.
      committer: None,
      date: fields[index * 4 + 3].to_owned(),
    })
  }
  commits
}
