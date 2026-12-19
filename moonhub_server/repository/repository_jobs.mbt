///|
pub type RepositoryJob = @repo_db.RepositoryJob

///|
pub type TeamRepository = @repo_db.TeamRepo

///|
pub async fn team_repositories(
  pool : @database.Database,
  team : @identity.TeamSummary,
) -> Array[TeamRepository] {
  pool.with_client(client => @repo_db.team_repos(client, team.id))
}

///|
pub async fn require_repository_job(
  pool : @database.Database,
  team : @identity.TeamSummary,
  name : String,
) -> RepositoryJob {
  pool.with_client(client => {
    let row = @repo_db.find_job(client, team.id, name)
    guard row is Some(row) else {
      raise @domain.NotFound(message="repository operation not found")
    }
    row
  })
}

///|
pub async fn require_repository_manager(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> Unit {
  @identity.require_team_member_access(pool, actor, team)
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(message="team owner or admin required")
  }
}

///|
pub async fn enqueue_repository(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  name : String,
  visibility : String,
  source_url : String,
  addresses~ : SshAddressConfig = no_ssh_address_config,
  write_token? : String,
) -> @domain.RepoId {
  require_repository_manager(pool, actor, team)
  let repo = @domain.parse_transport_repo("\{team.name_key}/\{name}")
  let lock = repository_write_lock(root, repo)
  defer lock.close()
  require_repository_manager(pool, actor, team)
  pool.with_client(c => {
    c.with_read_snapshot(client => {
      require_repository_name_available(client, repo)
    })
  })
  let source = if source_url.is_empty() {
    None
  } else {
    Some(resolve_repository_import_source(pool, actor, source_url, addresses))
  }
  let source_url = source.map(value => value.submitted_url).unwrap_or("")
  guard visibility == "private" || visibility == "public" else {
    raise @domain.BadRequest(message="visibility must be public or private")
  }
  guard !@fs.exists(repo.git_dir(root)) else {
    raise @domain.BadRequest(message="repository directory already exists")
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      // Serialize this final check with token revocation and the job insert.
      if write_token is Some(token) {
        let current = @identity.authenticate_access_token_tx(tx, token, "write")
        guard current.id == actor.id else {
          raise @domain.Forbidden(message="repository requester has changed")
        }
        guard @identity.can_manage_team_tx(tx, current, team.id) else {
          raise @domain.Forbidden(message="team owner or admin required")
        }
      }
      let row = @repo_db.reserve_name(tx, team.id, repo.name, visibility)
      guard row is Some(row) else {
        raise @domain.BadRequest(message="repository name is already taken")
      }
      let id : Int64 = row.id
      match source {
        Some({ local_id: Some(source_id), .. }) => {
          let _ = @repo_db.enqueue_local(
            tx,
            id,
            actor.id,
            source_url,
            source_id,
          )
        }
        _ => {
          let _ = @repo_db.enqueue_external(tx, id, actor.id, source_url)
        }
      }
    })
  })
  repo
}

///|
pub async fn retry_repository_job(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  name : String,
) -> Unit {
  require_repository_manager(pool, actor, team)
  let changed = pool.with_client(client => {
    @repo_db.retry_job(client, actor.id, team.id, name)
  })
  guard changed == 1 else {
    raise @domain.NotFound(message="failed repository operation not found")
  }
}

///|
pub async fn discard_repository_job(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  name : String,
) -> Unit {
  require_repository_manager(pool, actor, team)
  let job = require_repository_job(pool, team, name)
  guard job.status == "failed" else {
    raise @domain.BadRequest(message="only failed operations can be discarded")
  }
  let lock = repository_write_lock(root, job.repo)
  defer lock.close()
  require_repository_manager(pool, actor, team)
  guard require_repository_job(pool, team, name).id == job.id else {
    raise @domain.BadRequest(
      message="repository has changed; reload its settings",
    )
  }
  guard !@fs.exists(job.repo.git_dir(root)) else {
    raise @domain.BadRequest(
      message="repository data exists; ask an operator to inspect it before discarding",
    )
  }
  let changed = pool.with_client(client => @repo_db.discard_job(client, job.id))
  guard changed == 1 else {
    raise @domain.NotFound(message="failed repository operation not found")
  }
}
