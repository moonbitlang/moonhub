///|
pub using @queries {type TriggerEvent}

///|
pub async fn list_trigger_events(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[TriggerEvent] {
  let scope = @repository.repository_scope(pool, actor, repo)
  pool.with_client(client => @queries.list_trigger_events(client, scope.id))
}
