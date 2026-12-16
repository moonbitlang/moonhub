///|
let saved_source_archive_limit : Int64 = 64L * 1024L * 1024L

///|
let repository_source_archive_limit : Int64 = 1024L * 1024L * 1024L

///|
fn source_archive_ref(pin : String, kind : String) -> String raise {
  guard pin.strip_prefix("refs/moonhub/pipelines/") is Some(suffix) else {
    raise InvalidRecord
  }
  "refs/moonhub/" + kind + "/" + suffix.to_owned()
}

///|
fn needs_implicit_archive(job : @workflow.Job) -> Bool {
  guard job.contents_read else { return false }
  if job.reusable_call is Some(call) {
    call.definition.jobs.any(needs_implicit_archive)
  } else {
    !job.steps.any(step => {
      step.uses is Some(uses) &&
      @protocol.is_explicit_checkout(uses, step.remote)
    })
  }
}

///|
async fn archive_has_substitutions(git_dir : String, sha : String) -> Bool {
  // Every tracked attribute rule enabling export-subst must name it, including
  // a macro definition. Keep the probe quiet even for large attribute files.
  let (code, _) = @async.with_timeout(
    30000,
    () => {
      @gitops.merge_git_command(git_dir, [
        "grep", "-q", "-a", "-F", "-e", "export-subst", sha, "--", ":(glob)**/.gitattributes",
      ])
    },
    error=@domain.BadRequest(
      message="pipeline source archive attributes probe timed out",
    ),
  )
  match code {
    0 => true
    1 => false
    _ =>
      raise @domain.BadRequest(
        message="source archive attributes could not be read",
      )
  }
}

///|
async fn archive_object(git_dir : String, reference : String) -> String? {
  match
    @gitops.merge_git_command(git_dir, [
      "rev-parse",
      "--verify",
      "--quiet",
      "--end-of-options",
      reference + "^{blob}",
    ]) {
    (0, raw) => {
      let id = raw.trim().to_owned()
      guard @gitops.valid_commit_sha(id) else { raise InvalidRecord }
      Some(id)
    }
    (1, _) => None
    _ => raise InvalidRecord
  }
}

///|
fn archive_git_env(git_dir : String) -> Map[String, String] {
  {
    "PATH": "/usr/bin:/bin",
    "HOME": "/nonexistent",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_ATTR_NOSYSTEM": "1",
    "GIT_OBJECT_DIRECTORY": git_dir + "/objects",
  }
}

///|
fn archive_git_args(directory : String, sha : String) -> Array[String] {
  [
    "-c", "core.hooksPath=/dev/null", "-c", "core.abbrev=no", "--git-dir", directory,
    "archive", "--format=tar.gz", sha,
  ]
}

///|
async fn prepare_source_archive_repository(
  git_dir : String,
  sha : String,
  temporary : String,
) -> Unit {
  ignore(
    @gitops.merge_git(git_dir, [
      "init",
      "--bare",
      "--quiet",
      "--template=",
      if sha.length() == 64 {
        "--object-format=sha256"
      } else {
        "--object-format=sha1"
      },
      temporary,
    ]),
  )
}

///|
async fn validate_archive_tree(git_dir : String, sha : String) -> Unit {
  let (code, tree) = @gitops.merge_git_command(
    git_dir,
    ["ls-tree", "-rz", "--full-tree", sha],
    strict_utf8=true,
  )
  guard code == 0 else {
    raise @domain.BadRequest(
      message=source_git_error("inspect the pinned tree", code, tree),
    )
  }
  validate_source_tree(tree, allow_git_entries=true)
}

///|
async fn source_archive_bytes(
  command : String,
  args : Array[String],
  env : Map[String, String],
  path : String,
  limit~ : Int64,
) -> Int64 {
  let file = @fs.open(
    path,
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
  )
  defer file.close()
  @async.with_task_group(group => {
    let (reader, output) = @process.read_from_process()
    defer reader.close()
    let (error_reader, error_output) = @process.read_from_process()
    defer error_reader.close()
    let child = @process.spawn(
      group,
      command,
      args,
      inherit_env=false,
      extra_env=env,
      stdin=@process.redirect_from_file("/dev/null"),
      stdout=output,
      stderr=error_output,
      cancel_handler=@process.hard_cancel(),
    )
    let diagnostic = group.spawn(() => read_source_diagnostic(error_reader))
    let mut size = 0L
    while reader.read_some(max_len=65536) is Some(chunk) {
      size += chunk.length().to_int64()
      guard size <= limit else {
        raise @domain.BadRequest(
          message="implicit source archive exceeds 1 GiB",
        )
      }
      file.write(chunk)
    }
    let code = child.wait()
    let diagnostic = diagnostic.wait()
    guard code == 0 else {
      raise @domain.BadRequest(
        message=source_git_error(
          "generate the source archive", code, diagnostic,
        ),
      )
    }
    size
  })
}

///|
async fn stream_source_archive_file(
  path : String,
  recheck : async () -> Unit,
  consume : async (Bytes) -> Unit,
) -> Unit {
  let file = @fs.open(path, mode=ReadOnly)
  defer file.close()
  while file.read_some(max_len=65536) is Some(bytes) {
    recheck()
    consume(bytes)
  }
}

///|
async fn write_archive_refs(
  git_dir : String,
  sha : String,
  temporary : String,
  metadata : String?,
) -> Unit {
  let head = if metadata is Some(id) {
    let (code, manifest) = @gitops.merge_git_command(
      git_dir,
      ["cat-file", "blob", id],
      limit=2097408,
    )
    guard code == 0 && manifest.split_once("\n") is Some((head, refs)) else {
      raise InvalidRecord
    }
    @fs.write_file(temporary + "/packed-refs", refs.to_owned())
    head.to_owned()
  } else {
    // Archive substitutions can inspect refs. Limit the view to public refs
    // and stream it directly to disk so long ref names do not fill a buffer.
    let (code, diagnostic) = @async.with_task_group(group => {
      let (error_reader, error_output) = @process.read_from_process()
      defer error_reader.close()
      let process = @process.spawn(
        group,
        "git",
        @gitops.git_args(git_dir, [
          "-c",
          "core.commitGraph=false",
          "for-each-ref",
          "--merged=" + sha,
          "--sort=refname",
          "--format=%(objectname) %(refname)",
          "refs/heads/",
          "refs/tags/",
        ]),
        inherit_env=false,
        extra_env=archive_git_env(git_dir),
        stdin=@process.redirect_from_file("/dev/null"),
        stdout=@process.redirect_to_file(temporary + "/packed-refs"),
        stderr=error_output,
        cancel_handler=@process.hard_cancel(),
      )
      let diagnostic = group.spawn(() => read_source_diagnostic(error_reader))
      (process.wait(), diagnostic.wait())
    })
    guard code == 0 else {
      raise @domain.BadRequest(
        message=source_git_error("enumerate archive refs", code, diagnostic),
      )
    }
    if @gitops.commit_at_ref(git_dir, "HEAD") == Some(sha) {
      let (code, target) = @gitops.merge_git_command(git_dir, [
        "symbolic-ref", "--quiet", "HEAD",
      ])
      let target = target.trim().to_owned()
      if code == 0 &&
        (target.has_prefix("refs/heads/") || target.has_prefix("refs/tags/")) {
        "ref: " + target
      } else {
        sha
      }
    } else {
      "ref: refs/moonhub/archive-head"
    }
  }
  @fs.write_file(temporary + "/HEAD", head + "\n")
}

///|
async fn check_source_archive_capacity(
  pool : @database.Database,
  git_dir : String,
  candidate : String,
  size : Int64,
  limit~ : Int64 = repository_source_archive_limit,
) -> Unit {
  // The caller holds the repository write lock across publication. A ref
  // without a run here was left behind by an interrupted publication.
  let prefix = "refs/moonhub/source-archives/"
  let unique : Set[String] = Set([])
  let orphaned = StringBuilder()
  let mut retained = 0L
  @async.with_task_group(group => {
    let (reader, stdout) = @process.read_from_process()
    defer reader.close()
    let child = @process.spawn(
      group,
      "git",
      @gitops.git_args(git_dir, [
        "for-each-ref", "--format=%(objectname) %(objectsize) %(refname)", prefix,
      ]),
      inherit_env=false,
      extra_env=archive_git_env(git_dir),
      stdin=@process.redirect_from_file("/dev/null"),
      stdout~,
      stderr=@process.redirect_to_file("/dev/null"),
      cancel_handler=@process.hard_cancel(),
    )
    while reader.read_until("\n") is Some(line) {
      guard line.split(" ").collect() is [object, bytes, reference] &&
        reference.strip_prefix(prefix) is Some(suffix) &&
        @gitops.valid_commit_sha(object.to_owned()) else {
        raise InvalidRecord
      }
      let pin = "refs/moonhub/pipelines/" + suffix.to_owned()
      let used = pool.with_client(client => {
        client.query_opt("SELECT id FROM pipeline_run WHERE source_ref=?", params=[
          pin,
        ])
        is Some(_)
      })
      if !used {
        orphaned.write_string("delete \{reference} \{object}\n")
      } else if !unique.contains(object.to_owned()) {
        let bytes = @string.parse_int64(bytes.to_owned())
        guard bytes >= 0L else { raise InvalidRecord }
        retained += bytes
        unique.insert(object.to_owned())
      }
    }
    guard child.wait() == 0 else { raise InvalidRecord }
  })
  let updates = orphaned.to_string()
  if !updates.is_empty() {
    ignore(
      @gitops.merge_git(
        git_dir,
        ["update-ref", "--no-deref", "--stdin"],
        input=updates,
      ),
    )
  }
  guard unique.contains(candidate) || retained + size <= limit else {
    raise @domain.BadRequest(
      message="repository saved pipeline source archives exceed 1 GiB",
    )
  }
}

///|
async fn write_bounded_source_archive(
  git_dir : String,
  view : String,
  sha : String,
  path : String,
  limit~ : Int64 = saved_source_archive_limit,
) -> Int64 {
  let file = @fs.open(
    path,
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
  )
  defer file.close()
  @async.with_task_group(group => {
    let (reader, stdout) = @process.read_from_process()
    defer reader.close()
    let (error_reader, stderr) = @process.read_from_process()
    defer error_reader.close()
    let child = @process.spawn(
      group,
      "git",
      archive_git_args(view, sha),
      inherit_env=false,
      extra_env=archive_git_env(git_dir),
      stdin=@process.redirect_from_file("/dev/null"),
      stdout~,
      stderr~,
      cancel_handler=@process.hard_cancel(),
    )
    let diagnostic = group.spawn(() => read_source_diagnostic(error_reader))
    let mut size = 0L
    while reader.read_some(max_len=65536) is Some(chunk) {
      size += chunk.length().to_int64()
      guard size <= limit else {
        raise @domain.BadRequest(
          message="saved pipeline source archive exceeds 64 MiB",
        )
      }
      file.write(chunk)
    }
    let code = child.wait()
    let diagnostic = diagnostic.wait()
    guard code == 0 else {
      raise @domain.BadRequest(
        message=source_git_error(
          "generate the saved source archive", code, diagnostic,
        ),
      )
    }
    size
  })
}

///|
async fn store_source_archive(
  pool : @database.Database,
  git_dir : String,
  reference : String,
  sha : String,
  metadata~ : String? = None,
  timeout_ms~ : Int32 = 30000,
) -> String {
  @async.with_timeout(
    timeout_ms,
    () => {
      let temporary = @fs.tmpdir(prefix="moonhub-source-archive-")
      defer @fs.rmdir(temporary, recursive=true)
      let view = temporary + "/repo.git"
      prepare_source_archive_repository(git_dir, sha, view)
      write_archive_refs(git_dir, sha, view, metadata)
      let path = temporary + "/source.tar.gz"
      let size = write_bounded_source_archive(git_dir, view, sha, path)
      let id = @gitops.merge_git(git_dir, [
          "hash-object", "--no-filters", "--", path,
        ])
        .trim()
        .to_owned()
      guard @gitops.valid_commit_sha(id) else { raise InvalidRecord }
      check_source_archive_capacity(pool, git_dir, id, size)
      ignore(
        @gitops.merge_git(git_dir, [
          "hash-object", "-w", "--no-filters", "--", path,
        ]),
      )
      ignore(
        @gitops.merge_git(
          git_dir,
          ["update-ref", "--no-deref", "--stdin"],
          input="create \{reference} \{id}\n",
        ),
      )
      id
    },
    error=@domain.BadRequest(
      message="pipeline source archive generation timed out",
    ),
  )
}

///|
/// Work based only on the immutable tree can be done before the write lock.
pub async fn source_archive_needs_freeze(
  git_dir : String,
  sha : String,
  definition : @workflow.Workflow,
) -> Bool {
  if !definition.jobs.any(needs_implicit_archive) ||
    !archive_has_substitutions(git_dir, sha) {
    return false
  }
  // Ineligible source trees still queue so checkout can report the error.
  try {
    @async.with_timeout(30000, () => validate_archive_tree(git_dir, sha))
    true
  } catch {
    @domain.BadRequest(_) | @gitops.GitOperationError::Failure(_) => false
    @async.TimeoutError =>
      raise @domain.BadRequest(
        message="pipeline source archive tree validation timed out",
      )
    err => raise err
  }
}

///|
// The caller holds the repository write lock. Only the operation that owns a
// new archive ref can roll it back. The publisher returns false when no run
// was committed, for example when a merge check was superseded.
pub async fn[A] with_source_archive(
  pool : @database.Database,
  git_dir : String,
  pin : String,
  sha : String,
  definition : @workflow.Workflow,
  publish : async () -> (A, Bool),
  freeze? : Bool,
) -> A {
  let reference = source_archive_ref(pin, "source-archives")
  let mut rollback = false
  defer (if rollback {
    @async.protect_from_cancel(() => {
      ignore(
        @gitops.merge_git(git_dir, ["update-ref", "--no-deref", "-d", reference]),
      )
    }) catch {
      _ => println("pipeline source archive cleanup failed for \{pin}")
    }
  })
  if freeze != Some(false) &&
    definition.jobs.any(needs_implicit_archive) &&
    archive_object(git_dir, reference) is None {
    let eligible = match freeze {
      Some(value) => value
      None => source_archive_needs_freeze(git_dir, sha, definition)
    }
    if eligible {
      rollback = true
      ignore(store_source_archive(pool, git_dir, reference, sha))
    }
  }
  let (value, committed) = publish()
  if committed {
    rollback = false
  }
  value
}

///|
// Parse the pinned job only once. Every subsequent read takes a new statement
// snapshot and compares the attempt, repository, run and commit to that pin.
priv struct ArchiveSource {
  repo : @domain.RepoId
  repository_id : Int64
  run_id : Int64
  job_id : Int64
  sha : String
  pin : String
}

///|
async fn Coordinator::archive_source(
  self : Coordinator,
  id : Int64,
  token : String,
  hash : String,
  pinned? : ArchiveSource,
) -> ArchiveSource {
  self.pool.with_client(client => {
    let now = (self.clock)()
    let row = if pinned is Some(source) {
      client.query_opt(
        (
          $|SELECT live.authorized AS archive_chunk_allowed
          $|FROM (\{running_attempt_sql}) live
          $|WHERE live.id=?2 AND live.token_hash=?3 AND live.repository_id=?4
          $| AND live.run_id=?5 AND live.job_id=?6 AND live.commit_sha=?7
        ),
        params=[
          now,
          id,
          hash,
          source.repository_id,
          source.run_id,
          source.job_id,
          source.sha,
        ],
      )
    } else {
      client.query_opt(
        (
          $|SELECT live.authorized AS archive_chunk_allowed, live.repo_name, live.repository_id,
          $| live.run_id, live.job_id, live.commit_sha, t.name_key AS owner_name,
          $| original.source_ref, r.definition_version, r.definition_json, j.job_key,
          $| expanded.definition_json AS job_definition_json
          $|FROM (\{running_attempt_sql}) live
          $|JOIN team t ON t.id=live.team_id JOIN pipeline_run r ON r.id=live.run_id
          $|JOIN pipeline_run original ON original.id=COALESCE(r.public_run_id,r.id)
          $|JOIN pipeline_job j ON j.id=live.job_id
          $|LEFT JOIN pipeline_job_definition expanded ON expanded.job_id=j.id
          $|WHERE live.id=?2 AND live.token_hash=?3
        ),
        params=[now, id, hash],
      )
    }
    guard row is Some(row) else {
      self.authenticate_attempt(id, token)
      raise Conflict("source requires a running, authorized attempt")
    }
    guard (row.get_name("archive_chunk_allowed") : Bool) else {
      // Recheck under the writer lock. Commit any cancellation before raising.
      client.with_transaction(tx => {
        ignore(load_live_attempt(tx, id, token, (self.clock)()))
      })
      raise Conflict("source requires a running, authorized attempt")
    }
    if pinned is Some(source) {
      return source
    }
    guard attempt_job(row).contents_read else {
      raise @domain.Forbidden(message="job permissions deny contents access")
    }
    {
      repo: {
        owner: row.get_name("owner_name"),
        name: row.get_name("repo_name"),
      },
      repository_id: row.get_name("repository_id"),
      run_id: row.get_name("run_id"),
      job_id: row.get_name("job_id"),
      sha: row.get_name("commit_sha"),
      pin: row.get_name("source_ref"),
    }
  })
}

///|
pub async fn Coordinator::stream_source_archive(
  self : Coordinator,
  root : String,
  id : Int64,
  token : String,
  consume : async (Bytes) -> Unit,
) -> Unit {
  check_token(token)
  let hash = @identity.hash_token(token)
  let pinned = self.archive_source(id, token, hash)
  let { repo, sha, pin, .. } = pinned
  let recheck = async fn() {
    ignore(self.archive_source(id, token, hash, pinned~))
  }
  @async.with_timeout(30000, () => {
    let git_dir = @repository.resolve_repository_dir(root, repo)
    validate_archive_tree(git_dir, sha)
    let reference = source_archive_ref(pin, "source-archives")
    let archive = if archive_object(git_dir, reference) is Some(object) {
      Some(object)
    } else if archive_has_substitutions(git_dir, sha) {
      let lock = @repository.repository_write_lock(root, repo)
      defer lock.close()
      recheck()
      if archive_object(git_dir, reference) is Some(object) {
        Some(object)
      } else {
        let metadata = archive_object(
          git_dir,
          source_archive_ref(pin, "archive-metadata"),
        )
        Some(
          store_source_archive(self.pool, git_dir, reference, sha, metadata~),
        )
      }
    } else {
      None
    }
    let temporary = @fs.tmpdir(prefix="moonhub-archive-refs-")
    defer @fs.rmdir(temporary, recursive=true)
    let args = if archive is Some(object) {
      @gitops.git_args(git_dir, ["cat-file", "blob", object])
    } else {
      let view = temporary + "/repo.git"
      prepare_source_archive_repository(git_dir, sha, view)
      archive_git_args(view, sha)
    }
    recheck()
    let path = temporary + "/source.tar.gz"
    ignore(
      source_archive_bytes(
        "git",
        args,
        archive_git_env(git_dir),
        path,
        limit=repository_source_archive_limit,
      ),
    )
    stream_source_archive_file(path, recheck, consume)
  })
}
