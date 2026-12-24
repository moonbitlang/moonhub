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
pub async fn merge_git_command(
  git_dir : String,
  args : Array[String],
  input~ : String = "",
  limit~ : Int32 = 2097152,
  author~ : GitIdentity = system_git_identity,
  committer~ : GitIdentity = system_git_identity,
  author_date? : String,
  stdout_only~ : Bool = false,
  strict_utf8~ : Bool = false,
) -> (Int32, String) {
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
          writer.write(input)
          writer.close()
        })
        let bytes : Array[Byte] = []
        while reader.read_some(max_len=8192) is Some(chunk) {
          guard bytes.length() + chunk.length() <= limit else {
            raise Failure(
              message="Git output is too large; narrow the change or inspect it locally",
            )
          }
          for byte in chunk {
            bytes.push(byte)
          }
        }
        let code = process.wait()
        @async.pause()
        let bytes = Bytes::from_array(bytes)
        let text = if strict_utf8 {
          @utf8.decode(bytes) catch {
            @utf8.Malformed::_ =>
              raise Failure(message="Git output is not valid UTF-8")
          }
        } else {
          @utf8.decode_lossy(bytes)
        }
        (code, text)
      })
    },
    error=Failure(
      message="Git operation timed out; try again or inspect the branches locally",
    ),
  )
}

///|
pub async fn merge_git(
  git_dir : String,
  args : Array[String],
  input~ : String = "",
) -> String {
  let (code, output) = merge_git_command(git_dir, args, input~)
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
pub async fn branch_sha(git_dir : String, branch : String) -> String {
  guard !branch.is_empty() && branch.length() <= 200 else {
    raise Failure(message="invalid branch name")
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
  sha
}

///|
pub async fn file_lock(
  path : String,
  mode~ : @fs.Lock = Exclusive,
) -> @filelock.FileLock {
  @filelock.acquire(open_lock_file(path), mode~, timeout_ms=15000) catch {
    @async.TimeoutError =>
      raise Failure(
        message="repository is busy; retry after the current push or merge",
      )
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
  version : Int64
  target_branch : String
  source_sha : String
  target_sha : String
  base_sha : String
  merge_tree : String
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
  let source_sha = branch_sha(git_dir, source)
  let target_sha = branch_sha(git_dir, target)
  compare_commits(git_dir, source_sha, target_sha, target)
}

///|
pub async fn compare_commits(
  git_dir : String,
  source_sha : String,
  target_sha : String,
  target : String,
) -> Revision {
  guard valid_commit_sha(source_sha) && valid_commit_sha(target_sha) else {
    raise Failure(message="invalid comparison commits")
  }
  let (code, bases) = merge_git_command(git_dir, [
    "merge-base", "--all", target_sha, source_sha,
  ])
  let lines = split_lines(bases)
  guard code == 0 && lines.length() == 1 && valid_commit_sha(lines[0]) else {
    raise Failure(
      message="branches need exactly one common ancestor for this merge request",
    )
  }
  {
    version: 0L,
    target_branch: target,
    source_sha,
    target_sha,
    base_sha: lines[0],
    merge_tree: "",
    block_reason: "",
  }
}

///|
pub async fn merged_tree(git_dir : String, revision : Revision) -> String {
  guard revision.base_sha != revision.source_sha else {
    raise Failure(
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
      raise Failure(
        message="branches have conflicts; resolve them locally and push the source branch",
      )
    }
    raise InternalFailure(details="could not calculate merge: \{output}")
  }
  let tree = output.trim().to_owned()
  guard valid_commit_sha(tree) else {
    raise Failure(message="unexpected Git merge result")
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
// Retain bounded UTF-8 previews while draining the complete Git stream. Truncating
// after collecting stdout would still let valid long subjects exhaust its budget.
async fn revision_commit_metadata(
  git_dir : String,
  selection : Array[String],
) -> Array[RevisionCommitInfo] {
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
              "-c", "core.hooksPath=/dev/null", "-c", "core.commitGraph=false", "log",
              "-z", "--no-notes", "--no-show-signature", "--encoding=UTF-8", "--date=format-local:%Y-%m-%dT%H:%M:%SZ",
              "--pretty=tformat:%H%x00%s%x00%an%x00%ae%x00%cn%x00%ce%x00%cd", ..selection,
              "--",
            ],
          ),
          inherit_env=false,
          extra_env={
            "PATH": "/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "TZ": "UTC",
            "HOME": "/nonexistent",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
          },
          stdout=output,
          stderr=@process.redirect_to_file("/dev/null"),
        )
        let rows : Array[RevisionCommitInfo] = []
        let fields : Array[String] = []
        let bytes : Array[Byte] = []
        let mut discarded = false
        let mut incomplete_identity = false
        while reader.read_some(max_len=8192) is Some(chunk) {
          for byte in chunk {
            if byte == 0 {
              if discarded && fields.length() >= 2 && fields.length() <= 5 {
                incomplete_identity = true
              }
              let value = decode_git_preview(
                Bytes::from_array(bytes),
                discarded,
              )
              fields.push(if discarded { value + "…" } else { value })
              bytes.clear()
              discarded = false
              if fields.length() == 7 {
                guard rows.length() < 101 && valid_commit_sha(fields[0]) else {
                  raise InternalFailure(
                    details="unexpected merge request commit metadata",
                  )
                }
                rows.push({
                  hash: fields[0],
                  subject: fields[1],
                  author: fields[2],
                  // Matching prefixes alone cannot prove equal identities.
                  committer: if incomplete_identity {
                    Some(fields[4])
                  } else {
                    distinct_committer(
                      fields[2][:],
                      fields[3][:],
                      fields[4][:],
                      fields[5][:],
                    )
                  },
                  committed_at: fields[6],
                })
                fields.clear()
                incomplete_identity = false
              }
            } else {
              let limit = match fields.length() {
                1 => 2048
                2 | 3 | 4 | 5 => 512
                _ => 128
              }
              if bytes.length() < limit {
                bytes.push(byte)
              } else {
                discarded = true
              }
            }
          }
        }
        let code = process.wait()
        @async.pause()
        guard code == 0 && fields.is_empty() && bytes.is_empty() && !discarded else {
          raise InternalFailure(
            details="could not read merge request commit metadata",
          )
        }
        rows
      })
    },
    error=Failure(
      message="Git operation timed out; try again or inspect the branches locally",
    ),
  )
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
  guard valid_commit_sha(commit) else {
    raise @domain.BadRequest(
      message="commit must be a full lowercase commit SHA",
    )
  }
  let (type_code, object_type) = merge_git_command(git_dir, [
    "cat-file", "-t", commit,
  ])
  guard type_code == 0 && object_type.trim() == "commit" else {
    raise @domain.NotFound(
      message="commit is not part of this merge request version",
    )
  }
  let (source_code, _) = merge_git_command(git_dir, [
    "merge-base",
    "--is-ancestor",
    commit,
    revision.source_sha,
  ])
  guard source_code == 0 else {
    raise @domain.NotFound(
      message="commit is not part of this merge request version",
    )
  }
  let (target_code, output) = merge_git_command(git_dir, [
    "merge-base",
    "--is-ancestor",
    commit,
    revision.target_sha,
  ])
  if target_code == 0 {
    raise @domain.NotFound(
      message="commit is not part of this merge request version",
    )
  }
  guard target_code == 1 else {
    raise InternalFailure(
      details="could not check commit membership: \{output}",
    )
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
          git_args(git_dir, [
            "-c",
            "core.commitGraph=false",
            "rev-list",
            "--date-order",
            "--reverse",
            "\{revision.target_sha}..\{revision.source_sha}",
            "--",
          ]),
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
  let count = merge_git(git_dir, [
    "rev-list",
    "--count",
    "\{revision.target_sha}..\{revision.source_sha}",
  ])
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
