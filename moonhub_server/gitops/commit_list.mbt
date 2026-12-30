///|
fn commit_list_args(
  git_dir : String,
  rev : String,
  object_mode : GitObjectMode,
) -> Array[String] {
  git_args(
    git_dir,
    [
      ..path_log_args, "--date=short", "--format=%H%x00%s%x00%an%x00%ae%x00%cn%x00%ce%x00%ad",
      "-n", "50", rev, "--",
    ],
    object_mode~,
  )
}

///|
pub async fn list_commits(
  git_dir : String,
  rev : String,
  object_mode~ : GitObjectMode = RespectReplacements,
) -> Array[CommitInfo] {
  stream_commit_metadata("git", commit_list_args(git_dir, rev, object_mode))
}

///|
pub async fn TreeHistory::list_commits(
  self : TreeHistory,
  git_dir : String,
  sha : String,
) -> Array[CommitInfo] {
  if valid_commit_sha(sha) {
    let value = self.browse_query(CommitList(git_dir, sha), deferred=false, () => {
      Commits(
        stream_commit_metadata(
          "git",
          commit_list_args(git_dir, sha, RawObjects),
        ),
      )
    })
    guard value is Commits(rows) else {
      abort("invalid commit list cache value")
    }
    return rows
  }
  self.read_commit_list("git", commit_list_args(git_dir, sha, RawObjects))
}

///|
async fn TreeHistory::read_commit_list(
  self : TreeHistory,
  command : String,
  args : Array[String],
) -> Array[CommitInfo] {
  @async.with_timeout(5000, () => {
    self.front_slots.acquire()
    defer self.front_slots.release()
    stream_commit_metadata(command, args)
  })
}

///|
// Keep draining truncated fields through their NUL delimiter. MR pages select
// up to 101 hashes and bound retained fields without limiting total input.
async fn stream_commit_metadata(
  command : String,
  args : Array[String],
  max_rows~ : Int32 = 50,
  byte_limit~ : Int32? = Some(2097152),
) -> Array[CommitInfo] {
  @async.with_task_group(group => {
    let (reader, output) = @process.read_from_process()
    defer reader.close()
    let process = @process.spawn(
      group,
      command,
      args,
      cancel_handler=@process.hard_cancel(),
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
    let rows : Array[CommitInfo] = []
    let fields : Array[String] = []
    let bytes : Array[Byte] = []
    let mut discarded = false
    let mut incomplete_identity = false
    let mut remaining = byte_limit
    while reader.read_some(max_len=8192) is Some(chunk) {
      if remaining is Some(n) {
        guard chunk.length() <= n else {
          raise InternalFailure(details="Git commit list exceeds output limit")
        }
        remaining = Some(n - chunk.length())
      }
      for byte in chunk {
        if byte == 0 {
          if discarded && fields.length() >= 2 && fields.length() <= 5 {
            incomplete_identity = true
          }
          let value = decode_git_preview(Bytes::from_array(bytes), discarded)
          fields.push(if discarded { value + "…" } else { value })
          bytes.clear()
          discarded = false
          if fields.length() == 7 {
            guard rows.length() < max_rows && valid_commit_sha(fields[0]) else {
              raise InternalFailure(details="unexpected commit metadata")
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
              date: fields[6],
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
    guard code == 0 else {
      raise GitCommandFailed(code~, output="could not read commit metadata")
    }
    guard fields.is_empty() && bytes.is_empty() && !discarded else {
      raise InternalFailure(details="could not read commit metadata")
    }
    rows
  })
}
