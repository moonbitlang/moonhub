///|
pub async fn repository_open_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> (Int64, Int64) {
  pool.with_client(client => {
    let row = @store.counts(client, scope.id)
    (row.issues, row.pull_requests)
  })
}
