///|
async fn recover_refs(
  pool : @database.Database,
  root : String,
  after~ : Int64 = 0L,
) -> Int64 {
  let rows = pool.with_client(client => @queries.recovery_page(client, after))
  let mut cursor = 0L
  for row in rows {
    let scope : @repository.RepositoryScope = {
      id: row.id,
      team_id: row.team_id,
      repo: row.repo,
    }

    // Advance even when this repository needs operator intervention.
    cursor = scope.id.0
    try {
      let lock = @repository.repository_write_lock(root, scope.repo)
      defer lock.close()
      @repository.require_current_scope(pool, scope)
      let dir = @repository.resolve_repository_dir(root, scope.repo)
      @repository.recover_webhook_refs_locked(pool, scope, dir)
    } catch {
      _ =>
        println(
          "webhook push recovery requires inspection for repository \{scope.id}",
        )
    }
  }
  cursor
}
