///|
async fn Coordinator::source_snapshot(
  self : Coordinator,
  id : Int64,
  token : String,
) -> (@domain.RepoId, String, Int64) {
  self.pool.with_client(client => {
    client.with_transaction(
      tx => {
        let row = load_live_attempt(tx, id, token, (self.clock)())
        guard (row.get_name("status") : String) == "running" &&
          (row.get_name("cancel_at_ms") : Int64?) is None else {
          raise Conflict("source requires a running, authorized attempt")
        }
        guard attempt_job(row).contents_read else {
          raise @domain.Forbidden(
            message="job permissions deny contents access",
          )
        }
        let repo : @domain.RepoId = {
          owner: row.get_name("owner_name"),
          name: row.get_name("repo_name"),
        }
        (
          repo,
          (row.get_name("commit_sha") : String),
          (row.get_name("run_id") : Int64),
        )
      },
      immediate=true,
    )
  })
}

///|
fn validate_source_tree(
  tree : String,
  git_bundle~ : Bool = false,
) -> Unit raise {
  let mut count = 0
  for entry in tree.split("\u{0000}") {
    if entry.is_empty() {
      continue
    }
    count += 1
    guard count <= 10000 && entry.split_once("\t") is Some((meta, path)) else {
      raise @domain.BadRequest(message="source tree exceeds checkout limits")
    }
    // The legacy archive accepts regular files only. Bundle-capable runners
    // also support Git's symlink blobs and gitlinks in implicit archives.
    guard (
        meta.has_prefix("100644 blob ") ||
        meta.has_prefix("100755 blob ") ||
        (
          git_bundle &&
          (meta.has_prefix("120000 blob ") || meta.has_prefix("160000 commit "))
        )
      ) &&
      path.length() <= 1024 &&
      !path.has_prefix("/") &&
      !path.contains("\\") &&
      path.iter().all(ch => ch.to_int() >= 32 && ch.to_int() != 127) &&
      path
      .split("/")
      .all(part => {
        !["", ".", "..", ".git", ".home", ".tmp"].contains(part.to_owned())
      }) else {
      raise @domain.BadRequest(
        message="source contains unsupported file modes or reserved paths",
      )
    }
  }
}

///|
fn source_git_error(
  operation : String,
  code : Int32,
  output : String,
) -> String {
  let diagnostic = output
    .replace_all(old="\r", new=" ")
    .replace_all(old="\n", new=" ")
    .trim()
  let chars = diagnostic.to_array()
  let diagnostic = if chars.is_empty() {
    "no Git diagnostic was produced"
  } else {
    String::from_array(chars[:Int32::min(chars.length(), 512)])
  }
  "Git failed while attempting to " +
  operation +
  " (exit code " +
  code.to_string() +
  "): " +
  diagnostic
}

///|
pub async fn Coordinator::read_source(
  self : Coordinator,
  root : String,
  id : Int64,
  token : String,
) -> Bytes {
  let (repo, sha, _) = self.source_snapshot(id, token)
  let bytes = @async.with_timeout(30000, () => {
    let git_dir = @repository.resolve_repository_dir(root, repo)
    let (code, tree) = @gitops.merge_git_command(
      git_dir,
      ["ls-tree", "-rz", "--full-tree", sha],
      limit=2097152,
      strict_utf8=true,
    )
    guard code == 0 else {
      raise @domain.BadRequest(
        message="source checkout failed: " +
          source_git_error("inspect the pinned tree", code, tree),
      )
    }
    validate_source_tree(tree)
    @async.with_task_group(group => {
      let (reader, output) = @process.read_from_process()
      defer reader.close()
      let (error_reader, error_output) = @process.read_from_process()
      defer error_reader.close()
      let process = @process.spawn(
        group,
        "git",
        [
          "-c", "core.hooksPath=/dev/null", "--git-dir", git_dir, "archive", "--format=tar",
          sha,
        ],
        inherit_env=false,
        extra_env={
          "PATH": "/usr/bin:/bin",
          "HOME": "/nonexistent",
          "GIT_CONFIG_NOSYSTEM": "1",
          "GIT_CONFIG_GLOBAL": "/dev/null",
        },
        stdin=@process.redirect_from_file("/dev/null"),
        stdout=output,
        stderr=error_output,
      )
      let diagnostic = group.spawn(() => read_source_diagnostic(error_reader))
      let bytes : Array[Byte] = []
      while reader.read_some(max_len=8192) is Some(chunk) {
        guard bytes.length().to_int64() + chunk.length().to_int64() <=
          @protocol.max_source_bytes else {
          raise @domain.BadRequest(message="source archive is too large")
        }
        bytes.push_iter(chunk.iter())
      }
      let code = process.wait()
      let diagnostic = diagnostic.wait().trim().to_owned()
      guard code == 0 else {
        raise @domain.BadRequest(
          message="source checkout failed: " +
            source_git_error("create the source archive", code, diagnostic),
        )
      }
      Bytes::from_array(bytes)
    })
  })
  // Git I/O yields; reject access revoked or expired during archive generation.
  ignore(self.source_snapshot(id, token))
  bytes
}

///|
// Export only the pinned run commit through a disposable shallow repository.
pub async fn Coordinator::read_source_bundle(
  self : Coordinator,
  root : String,
  id : Int64,
  token : String,
) -> Bytes {
  let (repo, sha, _) = self.source_snapshot(id, token)
  let bytes = source_bundle(root, repo, sha)
  ignore(self.source_snapshot(id, token))
  bytes
}

///|
async fn read_source_diagnostic(reader : @process.ReadFromProcess) -> String {
  let diagnostic : Array[Byte] = []
  while reader.read_some(max_len=8192) is Some(chunk) {
    let remaining = 512 - diagnostic.length()
    if remaining > 0 {
      diagnostic.push_iter(chunk[:remaining].iter())
    }
  }
  @utf8.decode_lossy(Bytes::from_array(diagnostic))
  .replace_all(old="\r", new=" ")
  .replace_all(old="\n", new=" ")
}

///|
async fn source_bundle_command(
  command : String,
  args : Array[String],
  env : Map[String, String],
) -> (Int32, String) {
  @async.with_task_group(group => {
    let (reader, output) = @process.read_from_process()
    defer reader.close()
    let process = @process.spawn(
      group,
      command,
      args,
      inherit_env=false,
      extra_env=env,
      stdin=@process.redirect_from_file("/dev/null"),
      stdout=@process.redirect_to_file("/dev/null"),
      stderr=output,
    )
    let diagnostic = read_source_diagnostic(reader)
    (process.wait(), diagnostic)
  })
}

///|
async fn run_source_bundle_git(
  operation : String,
  args : Array[String],
  env : Map[String, String],
) -> Unit {
  let (code, diagnostic) = source_bundle_command(
    "git",
    ["-c", "core.hooksPath=/dev/null", ..args],
    env,
  )
  guard code == 0 else {
    raise @domain.BadRequest(
      message=source_git_error(operation, code, diagnostic),
    )
  }
}

///|
async fn source_bundle(
  root : String,
  repo : @domain.RepoId,
  sha : String,
  full_history~ : Bool = false,
  expanded_history_limit~ : Int64 = 268435456L,
) -> Bytes {
  guard @gitops.valid_commit_sha(sha) else {
    raise @domain.BadRequest(message="invalid source commit")
  }
  let generate : async () -> Bytes = () => {
    let git_dir = @repository.resolve_repository_dir(root, repo)
    let (code, tree) = @gitops.merge_git_command(
      git_dir,
      ["ls-tree", "-rz", "--full-tree", sha],
      limit=2097152,
      strict_utf8=true,
    )
    guard code == 0 else {
      raise @domain.BadRequest(
        message=source_git_error("inspect the pinned tree", code, tree),
      )
    }
    validate_source_tree(tree, git_bundle=true)
    let temporary = @fs.tmpdir(prefix="moonhub-source-bundle-")
    defer @fs.rmdir(temporary, recursive=true)
    let repository = temporary + "/source.git"
    let env : Map[String, String] = {
      "PATH": "/usr/bin:/bin",
      "HOME": "/nonexistent",
      "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null",
      "GIT_TERMINAL_PROMPT": "0",
    }
    let tags : Array[String] = []
    if full_history {
      let object_roots = [sha]
      let (code, refs) = @gitops.merge_git_command(
        git_dir,
        [
          "for-each-ref",
          "--merged=" + sha,
          "--format=%(objectname) %(refname)",
          "refs/tags/",
        ],
        limit=1048576,
      )
      guard code == 0 else {
        raise @domain.BadRequest(
          message=source_git_error("enumerate source tags", code, refs),
        )
      }
      for line in @domain.split_lines(refs) {
        guard line.split_once(" ") is Some((object, ref_)) &&
          @gitops.valid_commit_sha(object.to_owned()) &&
          ref_.has_prefix("refs/tags/") &&
          tags.length() < 4096 else {
          raise @domain.BadRequest(message="source tag limit exceeded")
        }
        tags.push(object.to_owned() + ":" + ref_.to_owned())
        object_roots.push(object.to_owned())
      }
      let (code, objects) = @gitops.merge_git_command(
        git_dir,
        ["rev-list", "--objects", "--no-object-names", "--stdin"],
        input=object_roots.join("\n") + "\n",
        limit=4194304,
      )
      guard code == 0 else {
        raise @domain.BadRequest(
          message=source_git_error(
            "enumerate source history objects", code, objects,
          ),
        )
      }
      let (code, sizes) = @gitops.merge_git_command(
        git_dir,
        ["cat-file", "--batch-check=%(objectsize)"],
        input=objects,
        limit=1048576,
      )
      guard code == 0 else {
        raise @domain.BadRequest(
          message=source_git_error(
            "inspect source history object sizes", code, sizes,
          ),
        )
      }
      let mut total = 0L
      for size in @domain.split_lines(sizes) {
        total += @string.parse_int64(size)
        guard total <= expanded_history_limit else {
          raise @domain.BadRequest(
            message="source history exceeds 256 MiB expanded object budget",
          )
        }
      }
    }
    run_source_bundle_git(
      "initialize the temporary bundle repository",
      ["init", "--bare", "--quiet", "--template=", repository],
      env,
    )
    if full_history {
      run_source_bundle_git(
        "fetch pinned source and tags",
        [
          "--git-dir", repository, "fetch", "--quiet", "--no-tags", "--", git_dir,
          sha, ..tags,
        ],
        env,
      )
    } else {
      // The temporary repository provides the only ref and treats the pinned
      // commit as a root. Git can pack its objects directly in a single pass.
      @fs.write_file(repository + "/shallow", sha + "\n", permission=0o600)
      env["GIT_OBJECT_DIRECTORY"] = git_dir + "/objects"
    }
    run_source_bundle_git(
      "set the pinned source ref",
      ["--git-dir", repository, "update-ref", "refs/heads/moonhub-source", sha],
      env,
    )
    @async.with_task_group(group => {
      let (reader, output) = @process.read_from_process()
      defer reader.close()
      let (error_reader, error_output) = @process.read_from_process()
      defer error_reader.close()
      let process = @process.spawn(
        group,
        "git",
        [
          "-c",
          "core.hooksPath=/dev/null",
          "--git-dir",
          repository,
          "bundle",
          "create",
          "-",
          "refs/heads/moonhub-source",
          ..if full_history {
            ["--tags"]
          } else {
            []
          },
        ],
        inherit_env=false,
        extra_env=env,
        stdin=@process.redirect_from_file("/dev/null"),
        stdout=output,
        stderr=error_output,
        cancel_handler=@process.hard_cancel(),
      )
      let diagnostic = group.spawn(() => read_source_diagnostic(error_reader))
      let data = @buffer.Buffer()
      while reader.read_some(max_len=65536) is Some(chunk) {
        guard data.length().to_int64() + chunk.length().to_int64() <=
          @protocol.max_source_bytes else {
          raise @domain.BadRequest(message="source bundle exceeds 64 MiB")
        }
        data.write_bytesview(chunk[:])
      }
      let code = process.wait()
      let diagnostic = diagnostic.wait()
      guard code == 0 else {
        raise @domain.BadRequest(
          message=source_git_error("create the source bundle", code, diagnostic),
        )
      }
      data.to_bytes()
    })
  }
  // Leave time for the runner to receive the bundle, or the timeout response.
  let timeout_seconds = if full_history { 30 } else { 45 }
  @async.with_timeout(
    timeout_seconds * 1000,
    generate,
    error=@domain.BadRequest(
      message="source bundle generation timed out after \{timeout_seconds} seconds",
    ),
  )
}
