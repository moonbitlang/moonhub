///|
fn source_archive_metadata_ref(pin : String) -> String raise {
  guard pin.strip_prefix("refs/moonhub/pipelines/") is Some(suffix) else {
    raise InvalidRecord
  }
  "refs/moonhub/archive-metadata/" + suffix.to_owned()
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
// The caller holds the repository write lock. The metadata is published with
// its tag object retention refs, so later Git pruning cannot change an archive.
pub async fn pin_source_archive(
  git_dir : String,
  pin : String,
  sha : String,
  definition : @workflow.Workflow,
) -> Unit {
  if definition.jobs.any(needs_implicit_archive) {
    capture_source_archive(git_dir, pin, sha)
  }
}

///|
async fn capture_source_archive(
  git_dir : String,
  pin : String,
  sha : String,
) -> Unit {
  let metadata_ref = source_archive_metadata_ref(pin)
  let (exists, _) = @gitops.merge_git_command(git_dir, [
    "show-ref", "--verify", "--quiet", metadata_ref,
  ])
  if exists == 0 {
    return
  }
  let (code, heads) = @gitops.merge_git_command(
    git_dir,
    [
      "for-each-ref",
      "--points-at=" + sha,
      "--format=%(objectname)%09%(refname)%09%(HEAD)",
      "refs/heads/",
    ],
    limit=1048576,
  )
  guard code == 0 else { raise InvalidRecord }
  // describe traverses ancestors of the archived commit. Capture only tags
  // that can participate in that search, including annotated tag objects.
  let (code, tag_refs) = @gitops.merge_git_command(
    git_dir,
    [
      "for-each-ref",
      "--merged=" + sha,
      "--format=%(objectname)%09%(refname)%09%(HEAD)",
      "refs/tags/",
    ],
    limit=1048576,
  )
  guard code == 0 else { raise InvalidRecord }
  let updates = StringBuilder()
  let metadata = StringBuilder()
  let mut head = if @gitops.commit_at_ref(git_dir, "HEAD") == Some(sha) {
    sha
  } else {
    "ref: refs/moonhub/archive-head"
  }
  let tags : Set[String] = Set([])
  for line in @domain.split_lines(heads + tag_refs) {
    guard line.split("\t").collect() is [id, ref_, current] &&
      @gitops.valid_commit_sha(id.to_owned()) else {
      raise InvalidRecord
    }
    if current == "*" {
      head = "ref: " + ref_.to_owned()
    }
    if ref_.has_prefix("refs/tags/") {
      let id = id.to_owned()
      if !tags.contains(id) {
        tags.insert(id)
        updates.write_string(
          "update refs/moonhub/archive-tag-objects/\{id} \{id}\n",
        )
      }
    }
    metadata.write_string("\{id} \{ref_}\n")
  }
  let hash = @gitops.merge_git(
      git_dir,
      ["hash-object", "-w", "--stdin"],
      input=head + "\n" + metadata.to_string(),
    )
    .trim()
    .to_owned()
  guard @gitops.valid_commit_sha(hash) else { raise InvalidRecord }
  updates.write_string("create \{metadata_ref} \{hash}\n")
  ignore(
    @gitops.merge_git(
      git_dir,
      ["update-ref", "--no-deref", "--stdin"],
      input=updates.to_string(),
    ),
  )
}

///|
async fn prepare_source_archive_repository(
  git_dir : String,
  pin : String,
  sha : String,
  temporary : String,
) -> Unit {
  let (code, manifest) = @gitops.merge_git_command(
    git_dir,
    ["cat-file", "blob", source_archive_metadata_ref(pin)],
    limit=2097408,
  )
  guard code == 0 && manifest.split_once("\n") is Some((head, refs)) else {
    raise InvalidRecord
  }
  ignore(
    @gitops.merge_git(git_dir, [
      "init",
      "--bare",
      "--quiet",
      if sha.length() == 64 {
        "--object-format=sha256"
      } else {
        "--object-format=sha1"
      },
      temporary,
    ]),
  )
  @fs.write_file(temporary + "/HEAD", head.to_owned() + "\n")
  @fs.write_file(temporary + "/packed-refs", refs.to_owned())
}

///|
pub async fn Coordinator::stream_source_archive(
  self : Coordinator,
  root : String,
  id : Int64,
  token : String,
  consume : async (Bytes) -> Unit,
) -> Unit {
  let (repo, sha, run_id) = self.source_snapshot(id, token)
  let pin : String = self.pool.with_client(client => {
    client
    .query_one(
      "SELECT original.source_ref FROM pipeline_run current JOIN pipeline_run original ON original.id=COALESCE(current.public_run_id,current.id) WHERE current.id=?",
      params=[run_id],
    )
    .get_name("source_ref")
  })
  @async.with_timeout(30000, () => {
    let git_dir = @repository.resolve_repository_dir(root, repo)
    let (found, _) = @gitops.merge_git_command(git_dir, [
      "show-ref",
      "--verify",
      "--quiet",
      source_archive_metadata_ref(pin),
    ])
    if found != 0 {
      // Runs created before ref capture pin their metadata on the first request.
      let lock = @repository.repository_write_lock(root, repo)
      defer lock.close()
      ignore(self.source_snapshot(id, token))
      capture_source_archive(git_dir, pin, sha)
    }
    let (code, tree) = @gitops.merge_git_command(
      git_dir,
      ["ls-tree", "-rz", "--full-tree", sha],
      strict_utf8=true,
    )
    guard code == 0 else {
      raise @domain.BadRequest(message="source checkout failed")
    }
    validate_source_tree(tree, git_bundle=true)
    let temporary = @fs.tmpdir(prefix="moonhub-archive-refs-")
    defer @fs.rmdir(temporary, recursive=true)
    prepare_source_archive_repository(git_dir, pin, sha, temporary)
    @async.with_task_group(group => {
      let (reader, output) = @process.read_from_process()
      defer reader.close()
      ignore(self.source_snapshot(id, token))
      let process = @process.spawn(
        group,
        "git",
        [
          "-c", "core.hooksPath=/dev/null", "-c", "core.abbrev=no", "--git-dir",
          temporary, "archive", "--format=tar.gz", sha,
        ],
        inherit_env=false,
        extra_env={
          "PATH": "/usr/bin:/bin",
          "HOME": "/nonexistent",
          "GIT_CONFIG_NOSYSTEM": "1",
          "GIT_CONFIG_GLOBAL": "/dev/null",
          "GIT_OBJECT_DIRECTORY": git_dir + "/objects",
        },
        stdin=@process.redirect_from_file("/dev/null"),
        stdout=output,
        stderr=@process.redirect_to_file("/dev/null"),
        cancel_handler=@process.hard_cancel(),
      )
      let mut chunk = reader.read_some(max_len=65536)
      while chunk is Some(bytes) {
        let next = reader.read_some(max_len=65536)
        if next is None && process.wait() != 0 {
          raise @domain.BadRequest(message="source checkout failed")
        }
        ignore(self.source_snapshot(id, token))
        consume(bytes)
        chunk = next
      }
      guard process.wait() == 0 else {
        raise @domain.BadRequest(message="source checkout failed")
      }
    })
  })
}
