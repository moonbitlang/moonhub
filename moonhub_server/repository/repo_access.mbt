///|
#derive(Eq, Debug)
pub(all) enum RepoOperation {
  Read
  Write
}

///|
async fn accessible_repository_scope(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  operation : RepoOperation,
) -> RepositoryScope? {
  query_accessible_repository_scope(
    @repo_db.access(pool, actor.id, repo.owner, repo.name),
    repo,
    operation,
  )
}

///|
fn query_accessible_repository_scope(
  row : @repo_db.Access?,
  repo : @domain.RepoId,
  operation : RepoOperation,
) -> RepositoryScope? {
  guard row is Some(row) else { return None }
  let is_admin : Bool = row.is_site_admin
  let role : String? = row.role
  let collab : String? = row.collaborator_role
  let visibility : String = row.visibility
  let can_write = is_admin ||
    role is Some("owner" | "admin" | "member") ||
    collab is Some("write" | "maintain")
  let can_read = can_write || collab == Some("read") || visibility == "public"
  guard (operation == Write && can_write) || (operation == Read && can_read) else {
    return None
  }
  Some({ id: row.id, team_id: row.team_id, repo, })
}

///|
pub async fn can_access_repository(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  operation : RepoOperation,
) -> Bool {
  accessible_repository_scope(pool, actor, repo, operation) is Some(_)
}

///|
pub async fn authorize_repository(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  operation : RepoOperation,
) -> Unit {
  guard can_access_repository(pool, actor, repo, operation) else {
    // Do not reveal whether a private repository exists to an unauthorized user.
    raise @domain.NotFound(message="repository not found or access denied")
  }
}

///|
pub async fn writable_repository_scope(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> RepositoryScope {
  guard accessible_repository_scope(pool, actor, repo, Write) is Some(scope) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  scope
}

///|
/// Authorize read access and report whether the actor may also write, in one query.
pub async fn repository_read_access(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
  repo : @domain.RepoId,
) -> (RepositoryScope, Bool) {
  match actor {
    Some(actor) => {
      guard @repo_db.access(pool, actor.id, repo.owner, repo.name) is Some(row) else {
        raise @domain.NotFound(message="repository not found or access denied")
      }
      let can_write = row.is_site_admin ||
        row.role is Some("owner" | "admin" | "member") ||
        row.collaborator_role is Some("write" | "maintain")
      let can_read = can_write ||
        row.collaborator_role == Some("read") ||
        row.visibility == "public"
      guard can_read else {
        raise @domain.NotFound(message="repository not found or access denied")
      }
      ({ id: row.id, team_id: row.team_id, repo, }, can_write)
    }
    None => {
      guard @repo_db.public_scope(pool, repo.owner, repo.name) is Some(row) else {
        raise @domain.NotFound(message="repository not found or access denied")
      }
      ({ id: row.id, team_id: row.team_id, repo, }, false)
    }
  }
}

///|
/// Anonymous readers may only see registered, ready, public repositories.
/// Authenticated readers retain the existing active-account and membership policy.
async fn try_readable_repository_scope(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
  repo : @domain.RepoId,
) -> RepositoryScope? {
  if actor is Some(actor) {
    accessible_repository_scope(pool, actor, repo, Read)
  } else {
    @repo_db.public_scope(pool, repo.owner, repo.name).map(row => {
      id: row.id,
      team_id: row.team_id,
      repo,
    })
  }
}

///|
pub async fn can_read_repository(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
  repo : @domain.RepoId,
) -> Bool {
  try_readable_repository_scope(pool, actor, repo) is Some(_)
}

///|
/// Lists ready repositories visible to the caller directly from PostgreSQL in
/// deterministic `owner/name` order, matching `namespace_repositories` and the
/// native API without scanning the repository filesystem on every homepage hit.
pub async fn visible_repositories(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
) -> Array[@domain.RepoId] {
  let rows = match actor {
    Some(actor) => @repo_db.readable_names(pool, actor.id)
    None => @repo_db.public_names(pool)
  }
  rows.map(row => { owner: row.owner, name: row.name, })
}

///|
/// Repositories of a namespace that the actor may see. A manager also sees
/// names that are still being prepared, so their status page stays reachable.
pub async fn namespace_repositories(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
  team : @identity.TeamSummary,
  can_manage : Bool,
) -> Array[TeamRepository] {
  if can_manage {
    team_repositories(pool, team)
  } else if actor is Some(actor) {
    @repo_db.readable_team_repos(pool, team.id, actor.id)
  } else {
    @repo_db.public_team_repos(pool, team.id)
  }
}

///|
pub async fn resolve_repository_dir(
  root : String,
  repo : @domain.RepoId,
) -> String {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let expected = repo.git_dir(root)
  let actual = @fs.realpath(expected) catch {
    _ => raise @domain.NotFound(message="repository not found")
  }
  // An alias to another namespace must not bypass that namespace's ACL.
  guard actual == expected && @fs.exists("\{actual}/HEAD") else {
    raise @domain.NotFound(message="repository not found")
  }
  actual
}

///|
/// One page of ready repositories visible to an active account.
pub async fn list_accessible_repositories(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  owner : String?,
  page : Int64,
) -> (Array[@domain.RepoId], Bool) {
  guard page >= 1L && page <= @domain.max_page else {
    raise @domain.BadRequest(message="invalid page")
  }
  if owner is Some(owner) {
    guard @domain.valid_repo_owner(owner) else {
      raise @domain.BadRequest(message="invalid namespace")
    }
  }
  let owner = owner.unwrap_or("")
  let rows = @repo_db.visible_names(
    pool,
    actor.id,
    owner,
    (page - 1L) * @domain.fixed_page_size,
  )
  let items : Array[@domain.RepoId] = []
  for row in rows.iter().take(@domain.fixed_page_size.to_int()) {
    items.push({ owner: row.owner, name: row.name, })
  }
  (items, rows.length() > 50)
}
