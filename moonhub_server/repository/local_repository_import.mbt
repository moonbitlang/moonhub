///|
pub struct ResolvedRepoImport {
  submitted_url : String
  transport : SshImportSource
  local_id : Int64?
}

///|
async fn readable_source_repository(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
) -> @domain.RepoId {
  let repo : @domain.RepoId = pool.with_client(client => {
    let row = @repo_db.local_name(client, id)
    guard row is Some(row) else {
      raise @domain.NotFound(
        message="source repository not found or access denied",
      )
    }
    { owner: row.owner, name: row.name, }
  })
  authorize_repository(pool, actor, repo, Read)
  repo
}

///|
pub async fn resolve_repository_import_source(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  source_url : String,
  addresses : SshAddressConfig,
) -> ResolvedRepoImport {
  let source = parse_ssh_import_source(source_url)
  let endpoint : SshEndpoint = { host: source.host, port: source.port, }
  let is_local = effective_ssh_endpoint(pool, addresses) == Some(endpoint) ||
    addresses.internal == Some(endpoint)
  if !is_local {
    return { submitted_url: source.url, transport: source, local_id: None, }
  }
  guard source.user == "git" else {
    raise @domain.BadRequest(message="this instance uses the git SSH username")
  }
  let repo = @domain.parse_transport_repo(source.path)
  authorize_repository(pool, actor, repo, Read)
  let id : Int64 = pool.with_client(client => {
    let row = @repo_db.local_id(client, repo.owner, repo.name)
    guard row is Some(row) else {
      raise @domain.NotFound(
        message="source repository not found or access denied",
      )
    }
    row.id
  })
  guard addresses.internal is Some(internal) else {
    raise @domain.BadRequest(
      message="internal SSH connection is not configured",
    )
  }
  {
    submitted_url: source.url,
    transport: parse_ssh_import_source(internal.clone_url(repo)),
    local_id: Some(id),
  }
}

///|
pub async fn pin_legacy_repository_source(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  job : RepositoryJob,
  addresses : SshAddressConfig,
) -> RepositoryJob {
  if job.source_kind != "legacy" || job.source_url.is_empty() {
    return job
  }
  let source = resolve_repository_import_source(
    pool,
    actor,
    job.source_url,
    addresses,
  )
  pool.with_client(client => {
    if source.local_id is Some(id) {
      let _ = @repo_db.pin_local(client, id, job.id)
    } else {
      let _ = @repo_db.pin_external(client, job.id)
    }
  })
  {
    ..job,
    source_kind: if source.local_id is Some(_) {
      "local"
    } else {
      "external"
    },
    source_repository_id: source.local_id,
  }
}

///|
pub async fn repository_job_source(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  job : RepositoryJob,
  addresses : SshAddressConfig,
) -> SshImportSource? {
  if job.source_url.is_empty() {
    return None
  }
  if job.source_kind == "local" {
    guard job.source_repository_id is Some(id) else {
      raise @domain.NotFound(message="source repository no longer exists")
    }
    let repo = readable_source_repository(pool, actor, id)
    guard addresses.internal is Some(internal) else {
      raise @domain.BadRequest(
        message="internal SSH connection is not configured",
      )
    }
    Some(parse_ssh_import_source(internal.clone_url(repo)))
  } else {
    Some(parse_ssh_import_source(job.source_url))
  }
}
