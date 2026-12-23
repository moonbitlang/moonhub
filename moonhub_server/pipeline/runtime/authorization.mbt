///|
pub async fn require_run_author(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> @repository.RepositoryScope {
  let current = @identity.active_user_by_name(pool, actor.name_key)
  guard current.id == actor.id else {
    raise @domain.Unauthorized(message="account changed")
  }
  let scope = @repository.repository_scope(pool, current, repo)
  @repository.authorize_repository(pool, current, repo, Write)
  guard @identity.can_manage_team(pool, current, scope.team_id) else {
    raise @domain.Forbidden(
      message="repository owner or admin required to create a pipeline run",
    )
  }
  scope
}

///|
priv enum ConfigWrite {
  Values
  DeploymentPolicy
  DependencyGrant(@repository.RepositoryScope?)
}

///|
async fn lock_config_repository(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
) -> @repo_db.Access {
  guard @repo_db.access_tx(tx, actor.id, scope.repo.owner, scope.repo.name)
    is Some(access) &&
    access.id == scope.id &&
    access.team_id == scope.team_id else {
    raise @domain.NotFound(message="repository changed or access denied")
  }
  access
}

///|
/// Keep the current account, membership and repository locked through the
/// revision check, mutation and audit. Policy changes also fence job claims.
async fn authorize_config_write(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  write : ConfigWrite,
) -> Unit {
  let access = lock_config_repository(tx, actor, scope)
  match write {
    DependencyGrant(source) => {
      guard access.is_site_admin else {
        raise @domain.Forbidden(
          message="site administrator required to manage dependency grants",
        )
      }
      if source is Some(source) {
        ignore(lock_config_repository(tx, actor, source))
      }
    }
    Values | DeploymentPolicy => {
      guard access.is_site_admin || access.role is Some("owner" | "admin") else {
        raise @domain.Forbidden(
          message="repository owner or admin required to change pipeline configuration",
        )
      }
      if write is DeploymentPolicy {
        tx.lock(Schedule(scope.id.0))
      }
    }
  }
  tx.lock(PipelineConfig(scope.id.0))
}
