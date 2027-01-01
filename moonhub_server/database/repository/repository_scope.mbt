///|
pub async fn lookup_scope(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  owner : String,
  name : String,
) -> Scope? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.namespace_id AS team_id, r.name, n.name_key AS owner
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|  AND (r.id = $1 OR (n.name_key = $2 AND r.name = $3))
    #|ORDER BY (r.id = $4) DESC
    #|LIMIT 1
  client
  .query_opt(sql, params=[repository_id.0, owner, name, repository_id.0])
  .map(row => Scope::{
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}

///|
pub async fn current_scope(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Scope? {
  let sql =
    // language = SQL
    #|SELECT r.id, r.namespace_id AS team_id, r.name, n.name_key AS owner
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.id = $1
    #|  AND r.ready = TRUE
  tx
  .query_opt(sql, params=[repository_id.0])
  .map(row => Scope::{
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}
