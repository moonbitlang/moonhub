///|
pub struct PublicScope {
  id : @domain.RepositoryId
  team_id : Int64
}

///|
pub async fn public_scope(
  client : @database.Database,
  owner : String,
  name : String,
) -> PublicScope? {
  let sql =
    // language = SQL
    #|SELECT repository.id, repository.namespace_id AS team_id
    #|FROM repository
    #|JOIN namespace ON namespace.id = repository.namespace_id
    #|WHERE namespace.name_key = $1
    #|  AND repository.name = $2
    #|  AND repository.ready = TRUE
    #|  AND repository.visibility = 'public'
  client
  .query_opt(sql, params=[owner, name])
  .map(row => PublicScope::{
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
  })
}

///|
pub async fn public_names(client : @database.Database) -> Array[Name] {
  let sql =
    // language = SQL
    #|SELECT n.name_key AS owner, r.name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|  AND r.visibility = 'public'
    #|ORDER BY n.name_key, r.name
  client
  .query_all(sql)
  .map(row => Name::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}

///|
pub(all) struct MaintenanceTarget {
  id : @domain.RepositoryId
  owner : String
  name : String
}

///|
pub async fn ready_maintenance_targets(
  client : @database.Database,
) -> Array[MaintenanceTarget] {
  let sql =
    // language = SQL
    #|SELECT r.id, n.name_key AS owner, r.name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|ORDER BY n.name_key, r.name
  client
  .query_all(sql)
  .map(row => MaintenanceTarget::{
    id: @ids.Id::new(row.get_name("id")),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}

///|
pub async fn ready_names(client : @database.Database) -> Array[Name] {
  let sql =
    // language = SQL
    #|SELECT n.name_key AS owner, r.name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|ORDER BY n.name_key, r.name
  client
  .query_all(sql)
  .map(row => Name::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}

///|
pub async fn readable_names(
  client : @database.Database,
  actor_id : @domain.UserId,
) -> Array[Name] {
  let sql =
    // language = SQL
    #|SELECT n.name_key AS owner, r.name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN collaboration_access access ON access.repository_id = r.id
    #|WHERE access.user_id = $1
    #|ORDER BY n.name_key, r.name
  client
  .query_all(sql, params=[actor_id.0])
  .map(row => Name::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}

///|
pub async fn visible_names(
  client : @database.Database,
  actor_id : @domain.UserId,
  owner : String,
  offset : Int64,
) -> Array[Name] {
  let sql =
    // language = SQL
    #|SELECT n.name_key AS owner, r.name
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN collaboration_access access ON access.repository_id = r.id
    #|WHERE access.user_id = $1
    #|  AND ($2 = '' OR n.name_key = $3)
    #|ORDER BY n.name_key, r.name
    #|LIMIT 51
    #|OFFSET $4
  client
  .query_all(sql, params=[actor_id.0, owner, owner, offset])
  .map(row => Name::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}
