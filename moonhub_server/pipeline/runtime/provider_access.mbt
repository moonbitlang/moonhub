///|
async fn cancel_unscoped_attempts(
  tx : @database.DbTransaction,
  provider_id : Int64,
  now : Int64,
) -> Unit {
  ignore(@queries.cancel_provider_jobs(tx, now, provider_id))
}

///|
pub async fn Coordinator::set_provider_scope(
  self : Coordinator,
  actor : @domain.CurrentUser,
  id : Int64,
  scope : ProviderScope,
  repositories : Array[@domain.RepoId],
) -> Unit {
  require_provider_admin(self.pool, actor)
  guard scope != AllRepositories || repositories.is_empty() else {
    raise @domain.BadRequest(
      message="All-repository scope cannot include a repository list.",
    )
  }
  guard repositories.length() <= 100 else {
    raise @domain.BadRequest(message="Select at most 100 repositories.")
  }
  let ids = [
    for repo in repositories => {
      @repository.repository_scope(self.pool, actor, repo).id
    }
  ]
  self.pool.with_client(client => {
    client.with_transaction(tx => {
      guard @queries.change_scope(tx, scope.value(), id) == 1 else {
        raise @domain.NotFound(message="provider not found")
      }
      ignore(@queries.clear_provider_repositories(tx, id))
      for repo_id in ids {
        ignore(@queries.add_repository(tx, id, repo_id))
      }
      cancel_unscoped_attempts(tx, id, (self.clock)())
    })
  })
}
