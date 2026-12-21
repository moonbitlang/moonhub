///|
pub async fn repository_open_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> (Int64, Int64) {
  let row = @store.counts(pool, scope.id)
  (row.issues, row.pull_requests)
}
