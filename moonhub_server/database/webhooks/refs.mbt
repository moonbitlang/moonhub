///|
pub struct Recovery {
  id : @domain.RepositoryId
  team_id : Int64
  repo : @domain.RepoId
}

///|
pub async fn recovery_page(
  client : @database.Database,
  after : Int64,
) -> Array[Recovery] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT r.id, r.team_id, r.name, t.name_key AS owner
    #|FROM webhook_ref_intent e
    #|JOIN repository r ON r.id = e.repository_id
    #|JOIN team t ON t.id = r.team_id
    #|WHERE e.state = 'prepared'
    #|  AND r.id > $1
    #|ORDER BY r.id
    #|LIMIT 20
  client
  .query_all(sql, params=[after])
  .map(row => {
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
  })
}
