///|
priv struct MirrorJob {
  id : Int64
  scope : RepositoryScope
  actor : @domain.CurrentUser
  url : String
  branch : String?
  host_keys : String
  force_push : Bool
  prune : Bool
  generation : Int64
  lease : String
  attempt_id : Int64
}

///|
async fn mirror_actor(
  pool : @database.Database,
  creator_id : @domain.UserId,
) -> @domain.CurrentUser {
  pool.with_client(client => {
    client.with_read_snapshot(reader => require_mirror_actor(reader, creator_id))
  })
}

///|
async fn require_mirror_actor(
  client : @database.DbReadSnapshot,
  creator_id : @domain.UserId,
) -> @domain.CurrentUser {
  guard @repo_db.mirror_actor(client, creator_id) is Some(row) else {
    raise @domain.Forbidden(message="mirror owner is no longer active")
  }
  {
    id: row.id,
    name_key: row.name_key,
    display_name: row.display_name,
    is_site_admin: row.is_site_admin,
    time_zone: None,
  }
}

///|
async fn claim_mirror(pool : @database.Database, id : Int64) -> MirrorJob? {
  pool.with_client(client => {
    client.with_transaction(tx => {
      // The per-mirror filesystem lock is already held: an old worker has stopped.
      ignore(@repo_db.expire_attempt(tx, id))
      ignore(@repo_db.expire_mirror(tx, id))
      guard @repo_db.pending_mirror(tx, id) is Some(row) else { return None }
      let repo : @domain.RepoId = { owner: row.owner, name: row.name, }
      let actor = require_mirror_actor(tx.reader(), row.creator_id)
      let scope = repository_scope_tx(tx, actor, repo)
      guard @identity.can_manage_team_tx(tx, actor, scope.team_id) else {
        raise @domain.Forbidden(message="repository owner or admin required")
      }
      let generation : Int64 = row.generation
      let lease = @identity.random_hex(16)
      ignore(@repo_db.start_mirror(tx, lease, id))
      let attempt_id : Int64 = @repo_db.insert_attempt(tx, id, generation)
      Some({
        id,
        scope,
        actor,
        url: row.url,
        branch: row.branch,
        host_keys: row.host_keys,
        force_push: row.force_push,
        prune: row.prune,
        generation,
        lease,
        attempt_id,
      })
    })
  })
}

///|
priv suberror MissingMirrorBranch

///|
async fn transfer_mirror(
  pool : @database.Database,
  root : String,
  job : MirrorJob,
  config : MirrorConfig,
) -> Unit {
  let target = parse_ssh_import_source(job.url)
  ignore(mirror_known_hosts(target, job.host_keys))
  let work = mirror_work_root(root)
  let directory = "\{work}/\{job.id}"
  @fs.mkdir(directory, permission=0o700) catch {
    err => if !@fs.exists(directory) { raise err }
  }
  guard @fs.kind(directory, follow_symlink=false) is Directory &&
    @fs.realpath(directory) == directory else {
    raise @domain.BadRequest(message="invalid mirror working directory")
  }
  let stage = "\{directory}/\{job.lease}.git"
  @fs.mkdir(stage, permission=0o700)
  defer @fs.rmdir(stage, recursive=true)
  let environment = {
    "PATH": "/usr/bin:/bin",
    "LANG": "C.UTF-8",
    "HOME": stage,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_TERMINAL_PROMPT": "0",
  }
  run_repository_command(
    ["-c", "core.hooksPath=/dev/null", "init", "--bare", stage],
    environment,
  )
  let refspecs = {
    let lock = repository_write_lock(root, job.scope.repo)
    defer lock.close()
    require_current_scope(pool, job.scope)
    let dir = resolve_repository_dir(root, job.scope.repo)
    ignore(require_mirror_manager(pool, job.actor, job.scope.repo))
    recover_ref_events_locked(pool, job.scope, dir)
    let refs = match job.branch {
      Some(branch) => {
        let refs = mirror_refspecs(dir, Some(branch))
        guard @gitops.branch_shas(dir, [branch]).contains(branch) else {
          raise MissingMirrorBranch
        }
        refs
      }
      None => mirror_refspecs(dir, None)
    }
    // Copy objects rather than sharing them: source GC cannot invalidate an in-flight snapshot.
    run_repository_command(
      [
        "--git-dir=\{stage}",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "protocol.allow=never",
        "-c",
        "protocol.file.allow=always",
        "fetch",
        "--no-tags",
        "--",
        dir,
        ..refs,
      ],
      environment,
    )
    refs
  }
  // Recheck the current account and namespace permission immediately before external I/O.
  ignore(
    require_mirror_manager(
      pool,
      mirror_actor(pool, job.actor.id),
      job.scope.repo,
    ),
  )
  let known_hosts = mirror_known_hosts(target, job.host_keys)
  environment["GIT_SSH_COMMAND"] = config.ssh_command
  environment["GIT_SSH_VARIANT"] = "ssh"
  let key : String = pool.with_client(client => {
    guard @repo_db.private_key(client, job.id) is Some(row) else {
      raise @domain.BadRequest(
        message="Save mirror settings to generate a dedicated SSH key",
      )
    }
    row.private_key
  })
  let identity = stage + "/mirror_identity"
  @fs.write_file(identity, key, create_mode=@fs.CreateNew, permission=0o600)
  defer @fs.remove(identity)
  let hosts_file = stage + "/known_hosts"
  @fs.write_file(
    hosts_file,
    known_hosts,
    create_mode=@fs.CreateNew,
    permission=0o600,
  )
  environment["MOONHUB_MIRROR_IDENTITY"] = identity
  environment["MOONHUB_MIRROR_KNOWN_HOSTS"] = hosts_file
  let args = [
    "--git-dir=\{stage}",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "protocol.allow=never",
    "-c",
    "protocol.ssh.allow=always",
    "push",
    "--porcelain",
  ]
  if job.branch is None && job.prune {
    args.push("--prune")
  }
  args.push("--")
  args.push(target.url)
  for spec in refspecs {
    args.push(
      if job.branch is None && job.force_push && !spec.has_prefix("^") {
        "+" + spec
      } else {
        spec
      },
    )
  }
  run_repository_command(args, environment)
}

///|
pub async fn sync_next_mirror(
  pool : @database.Database,
  root : String,
  config : MirrorConfig,
) -> Bool {
  let id : Int64? = pool.with_client(client => {
    @repo_db.next_mirror(client).map(row => row.id)
  })
  guard id is Some(id) else { return false }
  let lock = mirror_lock(root, id)
  defer lock.close()
  let claimed = claim_mirror(pool, id) catch {
    @domain.Forbidden(_) | @domain.NotFound(_) => {
      pool.with_client(client => ignore(@repo_db.fail_mirror(client, id)))
      None
    }
    err => raise err
  }
  guard claimed is Some(job) else { return true }
  let error = try {
    @async.with_timeout(config.timeout_ms, () => {
      transfer_mirror(pool, root, job, config)
    })
    ""
  } catch {
    MissingMirrorBranch =>
      "Source branch is missing or has no commit. The destination was left unchanged. Restore the branch or edit the mirror."
    _ =>
      "Sync failed. Check that this mirror’s public key has write access, and verify the destination’s host fingerprint and branch protection; then retry."
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      ignore(
        @repo_db.finish_attempt(
          tx,
          if error.is_empty() {
            "succeeded"
          } else {
            "failed"
          },
          error,
          job.attempt_id,
        ),
      )
      ignore(
        @repo_db.finish_mirror(
          tx,
          job.generation,
          error.is_empty(),
          error,
          id,
          job.lease,
        ),
      )
      ignore(@repo_db.prune_attempts(tx, id))
    })
  })
  true
}

///|
async fn recover_mirror_repositories(
  pool : @database.Database,
  root : String,
  after : Int64,
) -> Int64 {
  let rows = pool.with_client(client => @repo_db.mirror_scopes(client, after))
  let mut cursor = 0L
  for row in rows {
    let scope : RepositoryScope = {
      id: row.id,
      team_id: row.team_id,
      repo: { owner: row.owner, name: row.name, },
    }
    cursor = scope.id.0
    try {
      let lock = repository_write_lock(root, scope.repo)
      defer lock.close()
      require_current_scope(pool, scope)
      let dir = resolve_repository_dir(root, scope.repo)
      recover_mirror_refs_locked(pool, scope, dir)
    } catch {
      _ =>
        println(
          "mirror ref recovery requires inspection for repository \{scope.id}",
        )
    }
  }
  cursor
}

///|
pub fn start_mirror_worker(
  pool : @database.Database,
  root : String,
  config : MirrorConfig,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, allow_failure=true, () => {
    let mut cursor = 0L
    for ;; {
      let processed = try {
        cursor = recover_mirror_repositories(pool, root, cursor)
        sync_next_mirror(pool, root, config)
      } catch {
        _ => {
          println("mirror worker could not process a sync; retrying")
          false
        }
      }
      if !processed {
        @async.sleep(1000)
      }
    }
  })
}
