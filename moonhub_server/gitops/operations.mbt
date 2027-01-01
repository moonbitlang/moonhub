///|
pub suberror GitOperationError {
  // Only application-authored messages belong in this public error variant.
  Failure(message~ : String)
  InternalFailure(details~ : String)
}

///|
pub impl Show for GitOperationError with fn output(self, logger) {
  match self {
    Failure(message~) => logger.write_string(message)
    InternalFailure(details~) => logger.write_string(details)
  }
}

///|
fn split_lines(value : String) -> Array[String] {
  value
  .split("\n")
  .filter(line => !line.is_empty())
  .map(line => line.to_owned())
  .collect()
}

///|
#derive(Eq)
pub(all) struct GitIdentity {
  name : String
  email : String
}

///|
pub let system_git_identity : GitIdentity = {
  name: "Moonhub",
  email: "merge@moonhub.invalid",
}

///|
pub async fn create_commit(
  git_dir : String,
  tree~ : String,
  parents~ : Array[String],
  message~ : String,
  author~ : GitIdentity,
  committer~ : GitIdentity,
  author_date? : String,
  failure_message~ : String,
) -> String {
  let args = ["-c", "i18n.commitEncoding=UTF-8", "commit-tree", tree]
  for parent in parents {
    args.push("-p")
    args.push(parent)
  }
  let (code, output) = merge_git_command(
    git_dir,
    args,
    input=message,
    author~,
    committer~,
    author_date?,
    stdout_only=true,
    strict_utf8=true,
  )
  let sha = output.trim().to_owned()
  guard code == 0 && valid_commit_sha(sha) else {
    raise @domain.BadRequest(message=failure_message)
  }
  sha
}

///|
async fn merge_git_bytes(
  git_dir : String,
  args : Array[String],
  object_mode~ : GitObjectMode = RawObjects,
  input~ : String = "",
  input_bytes? : Bytes,
  limit~ : Int32 = 2097152,
  author~ : GitIdentity = system_git_identity,
  committer~ : GitIdentity = system_git_identity,
  author_date? : String,
  stdout_only~ : Bool = false,
  limit_error~ : Error = Failure(
    message="Git output is too large; narrow the change or inspect it locally",
  ),
) -> (Int32, Bytes) {
  @async.with_timeout(
    60000,
    () => {
      @async.with_task_group(group => {
        let (reader, output) = @process.read_from_process()
        defer reader.close()
        let (stdin, writer) = @process.write_to_process()
        defer writer.close()
        let environment = {
          "PATH": "/usr/bin:/bin",
          "LANG": "C.UTF-8",
          "HOME": "/nonexistent",
          "GIT_CONFIG_NOSYSTEM": "1",
          "GIT_CONFIG_GLOBAL": "/dev/null",
          "GIT_TERMINAL_PROMPT": "0",
          "GIT_AUTHOR_NAME": author.name,
          "GIT_AUTHOR_EMAIL": author.email,
          "GIT_COMMITTER_NAME": committer.name,
          "GIT_COMMITTER_EMAIL": committer.email,
        }
        if author_date is Some(date) {
          environment["GIT_AUTHOR_DATE"] = date
        }
        let process = @process.spawn(
          group,
          "git",
          git_args(
            git_dir,
            [
              "-c", "core.hooksPath=/dev/null", "-c", "core.commitGraph=false", ..args,
            ],
            object_mode~,
          ),
          inherit_env=false,
          extra_env=environment,
          stdin~,
          stdout=output,
          stderr=if stdout_only {
            @process.redirect_to_file("/dev/null")
          } else {
            output
          },
        )
        group.spawn_bg(() => {
          match input_bytes {
            Some(raw) => writer.write(raw)
            None => writer.write(input)
          }
          writer.close()
        })
        let bytes : Array[Byte] = []
        while reader.read_some(max_len=8192) is Some(chunk) {
          guard bytes.length() + chunk.length() <= limit else {
            raise limit_error
          }
          for byte in chunk {
            bytes.push(byte)
          }
        }
        let code = process.wait()
        @async.pause()
        (code, Bytes::from_array(bytes))
      })
    },
    error=Failure(
      message="Git operation timed out; try again or inspect the branches locally",
    ),
  )
}

///|
pub async fn merge_git_command(
  git_dir : String,
  args : Array[String],
  object_mode~ : GitObjectMode = RawObjects,
  input~ : String = "",
  limit~ : Int32 = 2097152,
  author~ : GitIdentity = system_git_identity,
  committer~ : GitIdentity = system_git_identity,
  author_date? : String,
  stdout_only~ : Bool = false,
  strict_utf8~ : Bool = false,
  limit_error? : Error,
) -> (Int32, String) {
  let (code, bytes) = merge_git_bytes(
    git_dir,
    args,
    object_mode~,
    input~,
    limit~,
    author~,
    committer~,
    author_date?,
    stdout_only~,
    limit_error?,
  )
  let text = if strict_utf8 {
    @utf8.decode(bytes) catch {
      @utf8.Malformed::_ =>
        raise Failure(message="Git output is not valid UTF-8")
    }
  } else {
    @utf8.decode_lossy(bytes)
  }
  (code, text)
}

///|
pub async fn batch_read_utf8_blobs(
  git_dir : String,
  blobs : Array[String],
  max_blob_bytes~ : Int32,
) -> Array[Result[String, Error]] {
  if blobs.is_empty() {
    return []
  }
  let input = StringBuilder()
  for blob in blobs {
    input.write_string(blob)
    input.write_char('\n')
  }
  let limit = blobs.length() * (max_blob_bytes + 128)
  let (code, raw) = merge_git_bytes(
    git_dir,
    ["cat-file", "--batch"],
    input=input.to_string(),
    limit~,
    stdout_only=true,
  )
  guard code == 0 else {
    raise InternalFailure(details="git cat-file --batch failed")
  }
  let out : Array[Result[String, Error]] = []
  let mut pos = 0
  for blob in blobs {
    let mut nl = pos
    while nl < raw.length() && raw[nl] != b'\n' {
      nl += 1
    }
    guard nl < raw.length() else {
      raise InternalFailure(details="truncated git cat-file header")
    }
    let header = @utf8.decode(raw[pos:nl]) catch {
      _ => raise InternalFailure(details="invalid git cat-file header")
    }
    let parts = header.split(" ").collect()
    guard parts.length() == 3 && parts[0] == blob && parts[1] == "blob" else {
      raise InternalFailure(details="unexpected git cat-file record")
    }
    let byte_len = @string.parse_int(parts[2]) catch {
      _ => raise InternalFailure(details="invalid git blob size")
    }
    guard byte_len >= 0 && byte_len <= max_blob_bytes else {
      raise Failure(
        message="Git output is too large; narrow the change or inspect it locally",
      )
    }
    let body_start = nl + 1
    let body_end = body_start + byte_len
    guard body_end < raw.length() && raw[body_end] == b'\n' else {
      raise InternalFailure(details="truncated git cat-file body")
    }
    out.push(
      Ok(@utf8.decode(raw[body_start:body_end])) catch {
        @utf8.Malformed::_ =>
          Err(Failure(message="Git output is not valid UTF-8"))
      },
    )
    pos = body_end + 1
  }
  out
}

///|
pub async fn merge_git(
  git_dir : String,
  args : Array[String],
  object_mode~ : GitObjectMode = RawObjects,
  input~ : String = "",
) -> String {
  let (code, output) = merge_git_command(git_dir, args, object_mode~, input~)
  guard code == 0 else {
    raise InternalFailure(details="Git operation failed: \{output}")
  }
  output
}

///|
pub fn valid_commit_sha(value : String) -> Bool {
  (@shared.GitObjectId::parse(value) catch { _ => return false }) |> ignore
  true
}

///|
fn is_safe_branch_lookup(branch : String) -> Bool {
  guard !branch.is_empty() &&
    branch.length() <= 200 &&
    !branch.has_prefix("-") &&
    !branch.has_prefix("/") &&
    !branch.has_prefix(".") &&
    !branch.has_suffix("/") &&
    !branch.has_suffix(".") &&
    !branch.has_suffix(".lock") &&
    !branch.contains("..") &&
    !branch.contains("//") &&
    !branch.contains("/.") &&
    !branch.contains(".lock/") &&
    !branch.contains("@{") else {
    return false
  }
  for ch in branch {
    let code = ch.to_int()
    if code <= 0x20 ||
      code == 0x7f ||
      ch == '~' ||
      ch == '^' ||
      ch == ':' ||
      ch == '?' ||
      ch == '*' ||
      ch == '[' ||
      ch == '\\' {
      return false
    }
  }
  true
}

///|
async fn resolve_exact_branches(
  git_dir : String,
  branches : Array[String],
) -> Array[String] {
  for branch in branches {
    guard !branch.is_empty() && branch.length() <= 200 else {
      raise Failure(message="invalid branch name")
    }
  }
  let lookup : Array[String] = []
  for branch in branches {
    if is_safe_branch_lookup(branch) && !lookup.contains(branch) {
      lookup.push(branch)
    }
  }
  let resolved : Map[String, (String, String, String)] = Map([])
  if !lookup.is_empty() {
    let output = merge_git(
      git_dir,
      [
        "for-each-ref",
        "--format=%(refname:strip=2)%09%(objectname)%09%(objecttype)%09%(symref)",
        "--",
        ..lookup.map(branch => "refs/heads/" + branch),
      ],
    )
    for line in split_lines(output) {
      let parts = line.split("\t").map(s => s.to_owned()).collect()
      if parts.length() == 4 && lookup.contains(parts[0]) {
        resolved[parts[0]] = (parts[1], parts[2], parts[3])
      }
    }
  }
  let result : Array[String] = []
  for branch in branches {
    if resolved.get(branch) is Some((sha, kind, symref)) {
      guard symref.is_empty() else {
        raise Failure(message="symbolic branches are not supported")
      }
      guard kind == "commit" && valid_commit_sha(sha) else {
        raise Failure(message="branch '\{branch}' is missing or has no commits")
      }
      result.push(sha)
      continue
    }
    let reference = "refs/heads/\{branch}"
    let (valid, _) = merge_git_command(git_dir, ["check-ref-format", reference])
    guard valid == 0 else { raise Failure(message="invalid branch name") }
    let (symbolic, _) = merge_git_command(git_dir, [
      "symbolic-ref", "--quiet", reference,
    ])
    guard symbolic == 1 else {
      raise Failure(message="symbolic branches are not supported")
    }
    let (code, output) = merge_git_command(git_dir, [
      "rev-parse",
      "--verify",
      "\{reference}^{commit}",
    ])
    let sha = output.trim().to_owned()
    guard code == 0 && valid_commit_sha(sha) else {
      raise Failure(message="branch '\{branch}' is missing or has no commits")
    }
    result.push(sha)
  }
  result
}

///|
pub async fn branch_sha(git_dir : String, branch : String) -> String {
  resolve_exact_branches(git_dir, [branch])[0]
}

///|
pub let repository_busy_message : String = "repository is busy; retry after the current push or merge"

///|
pub async fn file_lock(
  path : String,
  mode~ : @fs.Lock = Exclusive,
) -> @filelock.FileLock {
  @filelock.acquire(open_lock_file(path), mode~, timeout_ms=15000) catch {
    @async.TimeoutError => raise Failure(message=repository_busy_message)
    err => raise err
  }
}

///|
pub async fn try_file_lock(
  path : String,
  mode~ : @fs.Lock = Exclusive,
) -> @filelock.FileLock? {
  @filelock.try_acquire(open_lock_file(path), mode~)
}

///|
async fn open_lock_file(path : String) -> @fs.File {
  let kind = Some(@fs.kind(path, follow_symlink=false)) catch {
    @os_error.OSError(_) as err if err.is_ENOENT() => None
    err => raise err
  }
  guard kind is (None | Some(Regular)) else {
    raise Failure(message="invalid file lock")
  }
  let lock = @fs.open(
    path,
    mode=ReadWrite,
    create_mode=OpenOrCreate,
    permission=0o600,
  )
  errdefer lock.close()
  guard lock.kind() is Regular && @fs.realpath(path) == path else {
    raise Failure(message="invalid file lock")
  }
  lock
}

///|
pub(all) struct Revision {
  range_activity_id : Int64
  target_branch : String
  source_sha : String
  target_sha : String
  base_sha : String
  merge_tree : String
  review_diff_hash : String?
  review_patch_id : String?
  block_reason : String
}

///|
pub async fn compare_branches(
  git_dir : String,
  source : String,
  target : String,
) -> Revision {
  guard source != target else {
    raise Failure(message="choose different source and target branches")
  }
  let shas = resolve_exact_branches(git_dir, [source, target])
  compare_commits(git_dir, shas[0], shas[1], target)
}

///|
pub async fn compare_commits(
  git_dir : String,
  source_sha : String,
  target_sha : String,
  target : String,
) -> Revision {
  guard compare_if_unique(git_dir, source_sha, target_sha, target)
    is Some(revision) else {
    raise Failure(
      message="branches need exactly one common ancestor for this merge request",
    )
  }
  revision
}

///|
// A missing or ambiguous merge base is a comparison result. A failed Git
// command is not evidence of a change to the reviewed range.
pub async fn compare_if_unique(
  git_dir : String,
  source_sha : String,
  target_sha : String,
  target : String,
) -> Revision? {
  guard valid_commit_sha(source_sha) && valid_commit_sha(target_sha) else {
    raise Failure(message="invalid comparison commits")
  }
  let (code, bases) = merge_git_command(
    git_dir,
    ["merge-base", "--all", target_sha, source_sha],
    stdout_only=true,
  )
  if code == 1 {
    return None
  }
  let lines = split_lines(bases)
  guard code == 0 && !lines.is_empty() && lines.iter().all(valid_commit_sha) else {
    raise InternalFailure(
      details="could not determine the comparison merge base",
    )
  }
  if lines.length() != 1 {
    return None
  }
  Some({
    range_activity_id: 0L,
    target_branch: target,
    source_sha,
    target_sha,
    base_sha: lines[0],
    merge_tree: "",
    review_diff_hash: None,
    review_patch_id: None,
    block_reason: "",
  })
}

///|
priv suberror ReviewDiffTooLarge {
  ReviewDiffTooLarge
}

///|
// Full object IDs, modes and quoted paths cover binaries, submodules and
// renames without depending on diff rendering, filters or rename heuristics.
pub async fn review_diff_hash(
  git_dir : String,
  revision : Revision,
  retry_errors~ : Bool = false,
) -> String? {
  let (code, changes) = merge_git_command(
    git_dir,
    [
      "-c",
      "core.quotePath=true",
      "diff-tree",
      "--raw",
      "--no-abbrev",
      "-r",
      "--no-renames",
      "--no-ext-diff",
      "--ignore-submodules=none",
      revision.base_sha,
      revision.source_sha,
      "--",
    ],
    stdout_only=true,
    strict_utf8=true,
    limit_error=ReviewDiffTooLarge,
  ) catch {
    ReviewDiffTooLarge => return None
    Failure(_) if !retry_errors => return None
    err => raise err
  }
  guard code == 0 else {
    if retry_errors {
      raise InternalFailure(details="could not compare the reviewed changes")
    }
    return None
  }
  Some(@crypto.bytes_to_hex_string(@crypto.sha256(@utf8.encode(changes))))
}

///|
fn normalize_patch_tree_meta(raw : String) -> String {
  let out = StringBuilder()
  for line in raw.split("\n") {
    if line.is_empty() {
      continue
    }
    match line.split_once("\t") {
      Some((meta, path)) => {
        let stripped = meta.strip_prefix(":").unwrap_or(meta)
        let parts = stripped.split(" ").collect()
        if parts.length() >= 5 {
          let old_mode = parts[0]
          let new_mode = parts[1]
          let status = parts[4]
          if old_mode == "160000" || new_mode == "160000" {
            // Submodule commit SHAs must remain bound verbatim.
            out.write_string(line.to_owned())
            out.write_char('\n')
          } else {
            out.write_string("\{old_mode} \{new_mode} \{status}\t\{path}\n")
          }
        } else {
          out.write_string(line.to_owned())
          out.write_char('\n')
        }
      }
      None => {
        out.write_string(line.to_owned())
        out.write_char('\n')
      }
    }
  }
  out.to_string()
}

///|
// Canonical patch fingerprint combining `git patch-id --stable` over the binary
// unified diff with path/mode/submodule metadata. Survives clean 3-way rebases
// while invalidating on any 1-byte code, binary, mode, rename, or submodule change.
pub async fn review_patch_id(
  git_dir : String,
  revision : Revision,
  retry_errors~ : Bool = false,
) -> String? {
  let (tree_code, tree_raw) = merge_git_command(
    git_dir,
    [
      "-c",
      "core.quotePath=true",
      "diff-tree",
      "--raw",
      "--no-abbrev",
      "-r",
      "--no-renames",
      "--no-ext-diff",
      "--ignore-submodules=none",
      revision.base_sha,
      revision.source_sha,
      "--",
    ],
    stdout_only=true,
    strict_utf8=true,
    limit_error=ReviewDiffTooLarge,
  ) catch {
    ReviewDiffTooLarge => return None
    Failure(_) if !retry_errors => return None
    err => raise err
  }
  guard tree_code == 0 else {
    if retry_errors {
      raise InternalFailure(details="could not inspect patch metadata")
    }
    return None
  }
  let (diff_code, diff_bytes) = merge_git_bytes(
    git_dir,
    [
      "-c",
      "core.quotePath=true",
      "diff",
      "--no-ext-diff",
      "--no-textconv",
      "--no-renames",
      "--binary",
      revision.base_sha,
      revision.source_sha,
      "--",
    ],
    stdout_only=true,
    limit_error=ReviewDiffTooLarge,
  ) catch {
    ReviewDiffTooLarge => return None
    Failure(_) if !retry_errors => return None
    err => raise err
  }
  guard diff_code == 0 else {
    if retry_errors {
      raise InternalFailure(details="could not compute review patch")
    }
    return None
  }
  let patch_id = if diff_bytes.is_empty() {
    ""
  } else {
    let (pid_code, pid_bytes) = merge_git_bytes(
      git_dir,
      ["patch-id", "--stable"],
      input_bytes=diff_bytes,
      stdout_only=true,
      limit=4096,
    ) catch {
      Failure(_) if !retry_errors => return None
      err => raise err
    }
    guard pid_code == 0 else {
      if retry_errors {
        raise InternalFailure(details="could not compute git patch-id")
      }
      return None
    }
    let text = @utf8.decode(pid_bytes) catch { _ => return None }
    let first = text
      .trim()
      .split(" ")
      .head()
      .map(s => s.to_owned())
      .unwrap_or("")
    if !first.is_empty() && !valid_commit_sha(first) {
      return None
    }
    first
  }
  let meta_digest = @crypto.bytes_to_hex_string(
    @crypto.sha256(@utf8.encode(normalize_patch_tree_meta(tree_raw))),
  )
  Some(
    @crypto.bytes_to_hex_string(
      @crypto.sha256(@utf8.encode("\{patch_id}\n\{meta_digest}")),
    ),
  )
}

///|
// A conflict or an already merged head is a definitive rejection. Propagate
// command failures separately so the queue can retry without losing the job.
pub async fn merged_tree(git_dir : String, revision : Revision) -> String {
  guard revision.base_sha != revision.source_sha else {
    raise @domain.BadRequest(
      message="source commits are already included in the target branch",
    )
  }
  let (code, output) = merge_git_command(git_dir, [
    "merge-tree",
    "--write-tree",
    revision.target_sha,
    revision.source_sha,
  ])
  guard code == 0 else {
    if code == 1 {
      raise @domain.BadRequest(
        message="branches have conflicts; resolve them locally and push the source branch",
      )
    }
    raise InternalFailure(details="could not calculate merge: \{output}")
  }
  let tree = output.trim().to_owned()
  guard valid_commit_sha(tree) else {
    raise InternalFailure(details="unexpected Git merge result")
  }
  tree
}

///|
pub struct RevisionCommitInfo {
  hash : String
  subject : String
  author : String
  committer : String?
  committed_at : String
}

///|
pub struct RevisionComparison {
  base_sha : String
  head_sha : String
  commit : RevisionCommitInfo?
  parent_count : Int32
}

///|
async fn revision_commit_metadata(
  git_dir : String,
  selection : Array[String],
) -> Array[RevisionCommitInfo] {
  let args = git_args(
    git_dir,
    [
      "-c", "core.hooksPath=/dev/null", "-c", "core.commitGraph=false", ..path_log_args,
      "--date=format-local:%Y-%m-%dT%H:%M:%SZ", "--pretty=tformat:%H%x00%s%x00%an%x00%ae%x00%cn%x00%ce%x00%cd",
      ..selection, "--",
    ],
    object_mode=RawObjects,
  )
  let rows = @async.with_timeout(
    60000,
    () => stream_commit_metadata("git", args, max_rows=101, byte_limit=None),
    error=Failure(
      message="Git operation timed out; try again or inspect the branches locally",
    ),
  ) catch {
    GitCommandFailed(_) =>
      raise InternalFailure(
        details="could not read merge request commit metadata",
      )
    err => raise err
  }
  rows.map(row => {
    hash: row.hash,
    subject: row.subject,
    author: row.author,
    committer: row.committer,
    committed_at: row.date,
  })
}

///|
// A Git failure must never be interpreted as a negative ancestry result.
pub async fn is_ancestor(dir : String, ancestor : String, tip : String) -> Bool {
  let (code, output) = merge_git_command(dir, [
    "merge-base", "--is-ancestor", ancestor, tip,
  ])
  match code {
    0 => true
    1 => false
    _ =>
      raise InternalFailure(
        details="could not check commit ancestry: " + output,
      )
  }
}

///|
fn review_commits(revision : Revision) -> Array[String] {
  [
    revision.source_sha,
    "^" + revision.base_sha,
    "^" + revision.target_sha,
    "--",
  ]
}

///|
pub async fn contains_review_commit(
  git_dir : String,
  revision : Revision,
  commit : String,
) -> Bool {
  guard valid_commit_sha(commit) else {
    raise @domain.BadRequest(
      message="commit must be a full lowercase commit SHA",
    )
  }
  let (type_code, object_type) = merge_git_command(git_dir, [
    "cat-file", "-t", commit,
  ])
  guard type_code == 0 && object_type.trim() == "commit" else { return false }
  is_ancestor(git_dir, commit, revision.source_sha) &&
  !is_ancestor(git_dir, commit, revision.base_sha) &&
  !is_ancestor(git_dir, commit, revision.target_sha)
}

///|
pub async fn revision_comparison(
  git_dir : String,
  revision : Revision,
  commit : String?,
) -> RevisionComparison {
  guard commit is Some(commit) else {
    return {
      base_sha: revision.base_sha,
      head_sha: revision.source_sha,
      commit: None,
      parent_count: 0,
    }
  }
  guard contains_review_commit(git_dir, revision, commit) else {
    raise @domain.NotFound(message="commit is not part of this comparison")
  }
  let metadata = revision_commit_metadata(git_dir, [
    "--no-walk", "--max-count=1", commit,
  ])
  let parents = split_lines(
      merge_git(git_dir, ["rev-list", "--parents", "--no-walk", commit, "--"]),
    )[0]
    .split(" ")
    .map(value => value.to_owned())
    .collect()
  guard metadata.length() == 1 &&
    metadata[0].hash == commit &&
    !parents.is_empty() else {
    raise InternalFailure(details="unexpected merge request commit metadata")
  }
  {
    base_sha: if parents.length() > 1 {
      parents[1]
    } else {
      merge_git(git_dir, ["hash-object", "-t", "tree", "--stdin"])
      .trim()
      .to_owned()
    },
    head_sha: commit,
    commit: Some(metadata[0]),
    parent_count: parents.length() - 1,
  }
}

///|
pub async fn revision_commits(
  git_dir : String,
  revision : Revision,
  page : Int64,
) -> Array[RevisionCommitInfo] {
  guard page > 0L && page <= 100000L else {
    raise @domain.BadRequest(message="invalid commit page")
  }
  // Git must order the complete graph before selecting a page. --skip and
  // --max-count operate before --reverse and would reverse each page instead.
  let selection : Array[String] = []
  @async.with_timeout(
    60000,
    () => {
      @async.with_task_group(group => {
        let (reader, output) = @process.read_from_process()
        defer reader.close()
        let process = @process.spawn(
          group,
          "git",
          git_args(
            git_dir,
            [
              "-c",
              "core.commitGraph=false",
              "rev-list",
              "--date-order",
              "--reverse",
              ..review_commits(revision),
            ],
            object_mode=RawObjects,
          ),
          inherit_env=false,
          extra_env={
            "PATH": "/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "HOME": "/nonexistent",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
          },
          stdout=output,
          stderr=@process.redirect_to_file("/dev/null"),
        )
        let bytes : Array[Byte] = []
        let mut row = 0L
        let skip = (page - 1L) * 100L
        while reader.read_some(max_len=8192) is Some(chunk) {
          for byte in chunk {
            if byte == 10 {
              let sha = @utf8.decode_lossy(Bytes::from_array(bytes)[:])
              guard valid_commit_sha(sha) else {
                raise InternalFailure(details="unexpected revision commit ID")
              }
              if row >= skip && selection.length() < 101 {
                selection.push(sha)
              }
              row += 1L
              bytes.clear()
            } else {
              guard bytes.length() < 64 else {
                raise InternalFailure(details="unexpected revision commit ID")
              }
              bytes.push(byte)
            }
          }
        }
        guard process.wait() == 0 && bytes.is_empty() else {
          raise InternalFailure(details="could not order revision commits")
        }
      })
    },
    error=Failure(
      message="Git operation timed out; try again or inspect the branches locally",
    ),
  )
  if selection.is_empty() {
    return []
  }
  let metadata = revision_commit_metadata(
    git_dir,
    ["--no-walk=unsorted", ..selection],
  )
  let by_sha = Map::from_array(metadata.map(info => (info.hash, info)))
  selection.map(sha => {
    guard by_sha.get(sha) is Some(info) else {
      raise InternalFailure(details="missing revision commit metadata")
    }
    info
  })
}

///|
pub async fn revision_commit_count(
  git_dir : String,
  revision : Revision,
) -> Int64 {
  let count = merge_git(
    git_dir,
    ["rev-list", "--count", ..review_commits(revision)],
  )
  @string.parse_int64(count.trim().to_owned())
}

///|
/// Resolve known branch names in a single Git process. Git's ref patterns can
/// match descendants, so only accept exact names and direct commit refs.
pub async fn branch_shas(
  git_dir : String,
  branches : Array[String],
) -> Map[String, String] {
  let output = merge_git(
    git_dir,
    [
      "for-each-ref",
      "--format=%(refname:strip=2) %(objectname) %(objecttype) %(symref)",
      "--",
      ..branches.map(branch => "refs/heads/" + branch),
    ],
  )
  let found : Map[String, String] = Map([])
  for line in split_lines(output) {
    let fields = line
      .trim_end()
      .split(" ")
      .map(part => part.to_owned())
      .collect()
    if fields is [name, sha, "commit"] &&
      branches.contains(name) &&
      valid_commit_sha(sha) {
      found[name] = sha
    }
  }
  found
}

///|
/// Earlier comparisons may predate the tree pin. Recreate any collected tree
/// from the historical commits and verify it against the recorded result.
pub async fn saved_merge_tree(git_dir : String, revision : Revision) -> String {
  let (code, kind) = merge_git_command(git_dir, [
    "cat-file",
    "-t",
    revision.merge_tree,
  ])
  if code == 0 && kind.trim() == "tree" {
    return revision.merge_tree
  }
  let tree = merged_tree(git_dir, revision)
  guard tree == revision.merge_tree else {
    raise Failure(
      message="merge result changed; refresh the comparison before continuing",
    )
  }
  tree
}

///|
// Bounded Git previews can end in the middle of a UTF-8 scalar.
fn decode_git_preview(bytes : Bytes, truncated : Bool) -> String {
  let end = bytes.length()
  if truncated && end > 0 {
    let mut leading = end - 1
    while leading > 0 && bytes[leading] >= 0x80 && bytes[leading] < 0xc0 {
      leading -= 1
    }
    let expected = if bytes[leading] >= 0xf0 {
      4
    } else if bytes[leading] >= 0xe0 {
      3
    } else if bytes[leading] >= 0xc0 {
      2
    } else {
      1
    }
    if end - leading < expected {
      return @utf8.decode_lossy(bytes[:leading])
    }
  }
  @utf8.decode_lossy(bytes)
}

///|
pub fn is_merge_queue_branch(branch : String) -> Bool {
  branch == "gh-readonly-queue" || branch.has_prefix("gh-readonly-queue/")
}

///|
// Inspect the raw commit header. Revision walks can hide parents at shallow
// boundaries, and replacement objects must never change the code under test.
pub async fn matches_test_merge(
  git_dir : String,
  revision : Revision,
  sha : String,
) -> Bool {
  guard valid_commit_sha(sha) &&
    valid_commit_sha(revision.merge_tree) &&
    revision.block_reason.is_empty() else {
    return false
  }
  let (status, raw) = merge_git_command(
    git_dir,
    ["cat-file", "--batch=%(objecttype)"],
    input=sha + "\n",
    stdout_only=true,
  )
  guard status == 0 && raw.split_once("\n\n") is Some((header, _)) else {
    return false
  }
  let lines = header.split("\n").map(line => line.to_owned()).collect()
  lines.length() >= 5 &&
  lines[0] == "commit" &&
  lines[1] == "tree \{revision.merge_tree}" &&
  lines.filter(line => line.has_prefix("parent ")) ==
  ["parent \{revision.target_sha}", "parent \{revision.source_sha}"] &&
  lines.any(line => line.has_prefix("committer "))
}
