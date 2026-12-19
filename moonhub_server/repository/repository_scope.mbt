///|
pub(all) struct RepositoryScope {
  id : @domain.RepositoryId
  repo : @domain.RepoId
  team_id : Int64
}

///|
pub async fn repository_scope(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> RepositoryScope {
  readable_repository_scope(pool, Some(actor), repo)
}

///|
pub async fn repository_scope_tx(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  operation~ : RepoOperation = Read,
) -> RepositoryScope {
  guard query_accessible_repository_scope(
      @repo_db.access_tx(tx, actor.id, repo.owner, repo.name),
      repo,
      operation,
    )
    is Some(scope) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  scope
}

///|
pub async fn readable_repository_scope(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
  repo : @domain.RepoId,
) -> RepositoryScope {
  guard try_readable_repository_scope(pool, actor, repo) is Some(scope) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  scope
}

///|
// Compare the original identity after any wait, before resolving data paths.
pub async fn require_current_scope(
  pool : @database.Database,
  expected : RepositoryScope,
) -> Unit {
  pool.with_client(client => {
    guard @repo_db.lookup_scope(
        client,
        expected.id,
        expected.repo.owner,
        expected.repo.name,
      )
      is Some(row) else {
      raise @domain.NotFound(message="repository not found")
    }
    guard (row.id : @domain.RepositoryId) == expected.id &&
      (row.team_id : Int64) == expected.team_id &&
      (row.owner : String) == expected.repo.owner &&
      (row.name : String) == expected.repo.name else {
      raise @domain.BadRequest(
        message="repository has changed; reload its settings",
      )
    }
  })
}

///|
// Validate a captured repository identity inside the caller's database
// transaction so path reuse cannot redirect an in-flight mutation.
pub async fn require_current_scope_tx(
  tx : @database.DbTransaction,
  expected : RepositoryScope,
) -> Unit {
  guard @repo_db.current_scope(tx, expected.id) is Some(row) else {
    raise @domain.NotFound(message="repository not found")
  }
  guard (row.team_id : Int64) == expected.team_id &&
    (row.owner : String) == expected.repo.owner &&
    (row.name : String) == expected.repo.name else {
    raise @domain.NotFound(message="repository has changed")
  }
}

///|
/// Recheck both permission and repository identity before serving a result.
pub async fn require_repository_read(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
  scope : RepositoryScope,
) -> Unit {
  let current = readable_repository_scope(pool, actor, scope.repo)
  guard current.id == scope.id && current.team_id == scope.team_id else {
    raise @domain.NotFound(message="repository has changed")
  }
}

///|
/// The caller holds the returned lifetime lock until the last Git operation.
pub async fn open_repository_read(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser?,
  scope : RepositoryScope,
) -> (@filelock.FileLock, String) {
  let reader = repository_reader_lock(root, scope.id)
  errdefer reader.close()
  require_repository_read(pool, actor, scope)
  let dir = resolve_repository_dir(root, scope.repo)
  require_repository_read(pool, actor, scope)
  (reader, dir)
}

///|
pub async fn[A] with_repository_write(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  scope : RepositoryScope,
  f : async (RepositoryScope, String) -> A,
) -> A {
  authorize_repository(pool, actor, scope.repo, Write)
  let lock = repository_write_lock(root, scope.repo)
  defer lock.close()
  authorize_repository(pool, actor, scope.repo, Write)
  require_current_scope(pool, scope)
  let git_dir = resolve_repository_dir(root, scope.repo)
  recover_ref_events_locked(pool, scope, git_dir)
  f(scope, git_dir)
}
