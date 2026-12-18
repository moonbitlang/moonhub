///|
pub struct PublicScope {
  id : @domain.RepositoryId
  team_id : Int64
}

///|
pub async fn public_scope(
  client : @database.DbClient,
  owner : String,
  name : String,
) -> PublicScope? {
  client
  .query_opt(
    (
      #|SELECT repository.id, repository.team_id FROM repository
      #|JOIN team ON team.id = repository.team_id
      #|WHERE team.name_key = ? AND repository.name = ?
      #|  AND repository.ready = 1 AND repository.visibility = 'public'
    ),
    params=[owner, name],
  )
  .map(row => PublicScope::{
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
  })
}

///|
pub async fn visible_names(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  owner : String,
  offset : Int64,
) -> Array[Name] {
  client
  .query_all(
    (
      #|SELECT t.name_key AS owner, r.name
      #|FROM repository r JOIN team t ON t.id = r.team_id
      #|JOIN collaboration_access access ON access.repository_id = r.id
      #|WHERE access.user_id = ? AND (? = '' OR t.name_key = ?)
      #|ORDER BY t.name_key, r.name
      #|LIMIT 51 OFFSET ?
    ),
    params=[actor_id, owner, owner, offset],
  )
  .map(row => Name::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}
