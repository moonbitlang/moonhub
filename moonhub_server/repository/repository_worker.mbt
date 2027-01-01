///|
async fn repository_work_directory(root : String) -> String {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let directory = "\{root}/.imports"
  if !@fs.exists(directory) {
    @fs.mkdir(directory, permission=0o700) catch {
      err => if !@fs.exists(directory) { raise err }
    }
  }
  guard @fs.realpath(directory) == directory &&
    @fs.kind(directory, follow_symlink=false) is Directory else {
    raise @domain.BadRequest(message="invalid repository staging directory")
  }
  directory
}

///|
async fn clean_repository_stage(
  work : String,
  id : Int64,
  token : String,
) -> Unit {
  if token.is_empty() {
    return
  }
  guard token.length() == 32 else {
    raise @domain.BadRequest(message="invalid repository staging token")
  }
  for ch in token {
    guard ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f') else {
      raise @domain.BadRequest(message="invalid repository staging token")
    }
  }
  let stage = "\{work}/\{id}-\{token}.git"
  if @fs.exists(stage) {
    guard @fs.realpath(stage) == stage else {
      raise @domain.BadRequest(message="invalid repository staging path")
    }
    @fs.rmdir(stage, recursive=true)
  }
}

///|
async fn run_repository_command(
  args : Array[String],
  environment : Map[String, String],
) -> Unit {
  @async.with_task_group(group => {
    let (reader, writer) = @process.read_from_process()
    defer reader.close()
    let process = @process.spawn(
      group,
      "git",
      args,
      inherit_env=false,
      extra_env=environment,
      stdin=@process.redirect_from_file("/dev/null"),
      stdout=writer,
      stderr=writer,
    )
    let diagnostic : Array[Byte] = []
    while reader.read_some(max_len=4096) is Some(chunk) {
      for byte in chunk {
        if diagnostic.length() < 8192 {
          diagnostic.push(byte)
        }
      }
    }
    let code = process.wait()
    // Git can exit with an ordinary failure code while cancellation terminates
    // its SSH child. Do not let that failure replace the enclosing timeout.
    @async.pause()
    guard code == 0 else {
      raise @domain.BadRequest(
        message="Git exited with status \{code}: \{@utf8.decode_lossy(Bytes::from_array(diagnostic))}",
      )
    }
  })
}

///|
async fn repository_job_actor(
  pool : @database.Database,
  job : RepositoryJob,
) -> @domain.CurrentUser {
  let row = @repo_db.requester(pool, job.requester_id)
  guard row is Some(row) else {
    raise @domain.Forbidden(message="the requesting user is no longer active")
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
async fn require_running_repository_job(
  client : @database.DbReadSnapshot,
  job : RepositoryJob,
) -> Unit {
  guard @repo_db.running_job(
      client,
      job.id,
      job.team_id,
      job.repo.owner,
      job.repo.name,
      job.stage_token,
    )
    is Some(_) else {
    raise @domain.BadRequest(
      message="repository operation changed; reload before retrying",
    )
  }
}

///|
async fn provision_repository(
  pool : @database.Database,
  root : String,
  config : RepoImportConfig?,
  job : RepositoryJob,
  stage : String,
  addresses : SshAddressConfig,
  mirror_config : MirrorConfig,
) -> Unit {
  let actor = repository_job_actor(pool, job)
  guard @identity.get_team_by_name_key(pool, job.repo.owner) is Some(team) else {
    raise @domain.NotFound(message="team not found")
  }
  guard team.id == job.team_id else {
    raise @domain.NotFound(message="repository team no longer matches")
  }
  require_repository_manager(pool, actor, team)
  let job = pin_legacy_repository_source(pool, actor, job, addresses)
  let source = repository_job_source(pool, actor, job, addresses)
  let checked = @domain.parse_transport_repo("\{job.repo.path()}.git")
  guard checked.path() == job.repo.path() else {
    raise @domain.BadRequest(message="invalid repository identity")
  }
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let destination = job.repo.git_dir(root)
  // Import into private staging without holding the repository lock. Publication
  // below revalidates the exact running job and token after the long transfer.
  let prepared = !@fs.exists(destination)
  if prepared {
    @fs.mkdir(stage, permission=0o700)
    let environment = {
      "PATH": "/usr/bin:/bin",
      "LANG": "C.UTF-8",
      "HOME": stage,
      "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null",
      "GIT_TERMINAL_PROMPT": "0",
    }
    if job.source_url.is_empty() {
      run_repository_command(
        [
          "-c", "core.hooksPath=/dev/null", "init", "--bare", "--initial-branch=main",
          stage,
        ],
        environment,
      )
    } else {
      let source = source.unwrap()
      let transport = resolve_worker_import_transport(
        pool,
        config,
        mirror_config,
        team.id,
        job.repo.owner,
        source,
      )
      let temp_dirs : Array[String] = []
      defer (for dir in temp_dirs {
        @fs.rmdir(dir, recursive=true) catch {
          _ => ()
        }
      })
      match transport {
        SelfService(private_key~, known_hosts~, connect_host~) => {
          let cred_dir = stage + ".ssh"
          @fs.mkdir(cred_dir, permission=0o700)
          temp_dirs.push(cred_dir)
          let identity_path = cred_dir + "/moonhub-import-identity"
          @fs.write_file(
            identity_path,
            private_key,
            create_mode=@fs.CreateNew,
            permission=0o600,
          )
          let hosts_path = cred_dir + "/moonhub-import-known-hosts"
          @fs.write_file(
            hosts_path,
            known_hosts,
            create_mode=@fs.CreateNew,
            permission=0o600,
          )
          environment["GIT_SSH_COMMAND"] = mirror_config.ssh_command
          environment["GIT_SSH_VARIANT"] = "ssh"
          environment["MOONHUB_MIRROR_HOST_ADDR"] = connect_host
          environment["MOONHUB_MIRROR_HOST_ALIAS"] = source.host
          environment["MOONHUB_MIRROR_IDENTITY"] = identity_path
          environment["MOONHUB_MIRROR_KNOWN_HOSTS"] = hosts_path
        }
        DeploymentManaged(credentials) => {
          guard config is Some(config) else {
            raise @domain.BadRequest(message="SSH imports are not configured")
          }
          environment["GIT_SSH"] = config.ssh_wrapper
          environment["GIT_SSH_VARIANT"] = "ssh"
          environment["MOONHUB_IMPORT_IDENTITY"] = credentials.identity
          environment["MOONHUB_IMPORT_KNOWN_HOSTS"] = credentials.known_hosts
        }
      }
      run_repository_command(
        [
          "-c",
          "protocol.allow=never",
          "-c",
          "protocol.ssh.allow=always",
          "-c",
          "core.hooksPath=/dev/null",
          "-c",
          "fetch.fsckObjects=true",
          "clone",
          "--mirror",
          "--no-local",
          "--",
          source.url,
          stage,
        ],
        environment,
      )
      run_repository_command(
        ["--git-dir=\{stage}", "config", "--remove-section", "remote.origin"],
        environment,
      )
      @gitops.maintain_browse_indexes(
        stage,
        pack_refs_threshold=0,
        force_commit_graph=true,
      )
    }
    @gitops.prepare_import_refs(stage, archive=true)
    @fs.write_file(
      "\{stage}/moonhub-provisioned",
      job.id.to_string(),
      permission=0o600,
    )
  }
  let lock = repository_write_lock(root, job.repo)
  defer lock.close()
  pool.with_read_snapshot(reader => require_running_repository_job(reader, job))
  let actor = repository_job_actor(pool, job)
  require_repository_manager(pool, actor, team)
  ignore(repository_job_source(pool, actor, job, addresses))
  pool.with_read_snapshot(client => {
    require_repository_name_available(client, job.repo)
  })
  let owner = "\{root}/\{job.repo.owner}"
  @fs.mkdir(owner, permission=0o750) catch {
    err => if !@fs.exists(owner) { raise err }
  }
  guard @fs.kind(owner, follow_symlink=false) is Directory &&
    @fs.realpath(owner) == owner else {
    raise @domain.BadRequest(
      message="repository owner directory must not be a symbolic link",
    )
  }
  if @fs.exists(destination) {
    // A prior publication can be recovered only by the same repository job.
    guard @fs.realpath(destination) == destination else {
      raise @domain.BadRequest(message="repository path already exists")
    }
    let marker = @fs.read_file("\{destination}/moonhub-provisioned").text() catch {
      _ => ""
    }
    guard marker == job.id.to_string() else {
      raise @domain.BadRequest(
        message="repository data already exists and will not be overwritten",
      )
    }
    @gitops.prepare_import_refs(destination, archive=true)
  } else {
    guard prepared else {
      raise @domain.BadRequest(
        message="repository publication was interrupted; retry",
      )
    }
    pool.with_read_snapshot(reader => {
      require_running_repository_job(reader, job)
    })
    @fs.rename(stage, destination, replace=false)
  }
  let branch = @gitops.default_ref(destination)
  let actor = repository_job_actor(pool, job)
  require_repository_manager(pool, actor, team)
  ignore(repository_job_source(pool, actor, job, addresses))
  pool.with_transaction(tx => {
    require_running_repository_job(tx.reader(), job)
    let _ = @repo_db.publish(tx, branch, job.id)
    let _ = @repo_db.finish_job(tx, job.id)
  })
}

///|
pub async fn run_next_repository_job(
  pool : @database.Database,
  root : String,
  config : RepoImportConfig?,
  addresses~ : SshAddressConfig = no_ssh_address_config,
  mirror_config~ : MirrorConfig = default_mirror_config,
) -> Bool {
  let exists = @repo_db.has_jobs(pool)
  guard exists is Some(_) else { return false }
  let work = repository_work_directory(root)
  let file = @fs.open(
    "\{work}/worker.lock",
    mode=ReadWrite,
    create_mode=OpenOrCreate,
    permission=0o600,
  )
  // A shared-volume lock serializes workers; a remaining running row belongs
  // to an interrupted operation once this worker owns the lock.
  guard @filelock.try_acquire(file) is Some(lock) else { return false }
  defer lock.close()
  let row = @repo_db.next_job(pool)
  guard row is Some(row) else { return false }
  let job = row
  let token = @identity.random_hex(16)
  let stage = "\{work}/\{job.id}-\{token}.git"
  let mut claimed = false
  defer (@async.protect_from_cancel(() => {
    @async.with_timeout(10000, () => clean_repository_stage(work, job.id, token))
  }) catch {
    err => println("repository staging cleanup failed: \{err}")
  })
  try {
    clean_repository_stage(work, job.id, job.stage_token)
    claimed = @repo_db.claim_job(
        pool,
        token,
        job.id,
        job.status,
        job.stage_token,
      ) ==
      1
    guard claimed else { return true }
    let timeout = config.map_or(300000, config => config.timeout_ms)
    @async.with_timeout(
      timeout,
      () => {
        provision_repository(
          pool,
          root,
          config,
          { ..job, stage_token: token, },
          stage,
          addresses,
          mirror_config,
        )
      },
      error=@domain.BadRequest(message="repository operation timed out"),
    )
  } catch {
    err if @async.is_being_cancelled() => {
      @async.pause()
      raise err
    }
    err => {
      println("repository job \{job.id} failed: \{err}")
      let message = match err {
        @domain.BadRequest(message~)
        | @domain.Forbidden(message~)
        | @domain.Unauthorized(message~)
        | @domain.NotFound(message~) => message
        @gitops.GitCommandFailed(code~, output~) =>
          "Git exited with status \{code}: \{output}"
        _ => "Repository operation failed: \{err}"
      }
      let _ = @repo_db.fail_job(
        pool,
        message,
        job.id,
        if claimed {
          "running"
        } else {
          job.status
        },
        if claimed {
          token
        } else {
          job.stage_token
        },
      )
    }
  }
  true
}

///|
pub fn start_repository_worker(
  pool : @database.Database,
  root : String,
  config : RepoImportConfig?,
  group : @async.TaskGroup[Unit],
  addresses~ : SshAddressConfig = no_ssh_address_config,
  mirror_config~ : MirrorConfig = default_mirror_config,
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      let processed = run_next_repository_job(
        pool,
        root,
        config,
        addresses~,
        mirror_config~,
      ) catch {
        err => {
          println("repository worker error: \{err}")
          false
        }
      }
      if !processed {
        @async.sleep(1000)
      }
    }
  })
}
