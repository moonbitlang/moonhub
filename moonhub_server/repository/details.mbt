///|
pub async fn create_empty_repository(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  visibility : String,
  addresses : SshAddressConfig,
  write_token~ : String,
  https_origin? : String,
) -> @v1.RepositoryResponse {
  ignore(@domain.parse_repo_name(repo.path()[:]))
  guard @identity.get_team_by_name_key(pool, repo.owner) is Some(team) else {
    raise @domain.NotFound(message="namespace not found")
  }
  let endpoint = effective_ssh_endpoint(pool, addresses)
  // The provisioner strips one transport suffix. Keep API names literal.
  let repo = enqueue_repository(
    pool,
    root,
    actor,
    team,
    repo.name + ".git",
    visibility,
    "",
    addresses~,
    write_token~,
  )
  {
    owner: repo.owner,
    name: repo.name,
    full_name: repo.path(),
    visibility: @v1.RepositoryVisibility::parse(visibility),
    state: Pending,
    default_branch: Nullable(None),
    clone_url: Nullable(endpoint.map(endpoint => endpoint.clone_url(repo))),
    https_clone_url: https_origin.map(origin => "\{origin}/\{repo.path()}.git"),
  }
}

///|
pub async fn repository_details(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  addresses : SshAddressConfig,
  expected_id? : @domain.RepositoryId,
  https_origin? : String,
) -> @v1.RepositoryResponse {
  let row = @repo_db.details(pool, repo.owner, repo.name)
  guard row is Some(row) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  let scope : RepositoryScope = { id: row.id, team_id: row.team_id, repo, }
  guard expected_id is None || expected_id == Some(scope.id) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  let ready : Bool = row.ready
  let transferring = (row.transfer_id : Int64?) is Some(_)
  let default_branch = if ready && !transferring {
    authorize_repository(pool, actor, repo, Read)
    let (reader, dir) = open_repository_read(pool, root, Some(actor), scope)
    defer reader.close()
    let branch = @gitops.default_ref(dir)
    require_repository_read(pool, Some(actor), scope)
    if branch == "HEAD" {
      None
    } else {
      Some(branch)
    }
  } else {
    guard @identity.can_manage_team(pool, actor, scope.team_id) else {
      raise @domain.NotFound(message="repository not found or access denied")
    }
    None
  }
  let status : String? = row.status
  {
    owner: repo.owner,
    name: repo.name,
    full_name: repo.path(),
    visibility: @v1.RepositoryVisibility::parse(row.visibility),
    state: @v1.RepositoryState::parse(
      if transferring {
        "transferring"
      } else if ready {
        "ready"
      } else {
        status.unwrap_or("pending")
      },
    ),
    default_branch: Nullable(default_branch),
    clone_url: Nullable(
      if transferring {
        None
      } else {
        effective_ssh_endpoint(pool, addresses).map(endpoint => {
          endpoint.clone_url(repo)
        })
      },
    ),
    https_clone_url: if transferring {
      None
    } else {
      https_origin.map(origin => "\{origin}/\{repo.path()}.git")
    },
  }
}
