///|
pub async fn repository_open_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> (Int64, Int64) {
  let row = @store.counts(pool, scope.id)
  (row.issues, row.pull_requests)
}

///|
pub async fn readable_repository_open_counts(
  pool : @database.Database,
  actor : @domain.CurrentUser?,
  repo : @domain.RepoId,
) -> (Int64, Int64) {
  let row = match actor {
    Some(actor) => @store.readable_counts(pool, actor.id, repo.owner, repo.name)
    None => @store.public_counts(pool, repo.owner, repo.name)
  }
  guard row is Some(row) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  (row.issues, row.pull_requests)
}
