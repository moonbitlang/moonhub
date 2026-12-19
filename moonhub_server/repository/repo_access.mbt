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
  pool.with_client(client => {
    query_accessible_repository_scope(
      @repo_db.access(client, actor.id, repo.owner, repo.name),
      repo,
      operation,
    )
  })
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
  let visibility : String = row.visibility
  guard is_admin ||
    role is Some("owner" | "admin" | "member") ||
    (operation == Read && visibility == "public") else {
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
    pool.with_client(client => {
      @repo_db.public_scope(client, repo.owner, repo.name).map(row => {
        id: row.id,
        team_id: row.team_id,
        repo,
      })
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
pub async fn visible_repositories(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser?,
) -> Array[@domain.RepoId] {
  let repos = @gitops.list_repositories(root)
  let visible = []
  for repo in repos {
    if can_read_repository(pool, actor, repo) {
      visible.push(repo)
    }
  }
  visible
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
  let repositories = team_repositories(pool, team)
  if can_manage {
    repositories
  } else {
    let visible = []
    for repo in repositories {
      if can_read_repository(pool, actor, {
          owner: team.name_key,
          name: repo.name,
        }) {
        visible.push(repo)
      }
    }
    visible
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
  guard page >= 1L && page <= 100000L else {
    raise @domain.BadRequest(message="invalid page")
  }
  if owner is Some(owner) {
    guard @domain.valid_repo_owner(owner) else {
      raise @domain.BadRequest(message="invalid namespace")
    }
  }
  let owner = owner.unwrap_or("")
  let rows = pool.with_client(client => {
    @repo_db.visible_names(client, actor.id, owner, (page - 1L) * 50L)
  })
  let items : Array[@domain.RepoId] = []
  for row in rows.iter().take(50) {
    items.push({ owner: row.owner, name: row.name, })
  }
  (items, rows.length() > 50)
}
