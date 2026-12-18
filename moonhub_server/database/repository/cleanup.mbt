///|
pub struct Garbage {
  id : Int64
  repository_id : @domain.RepositoryId
  resource_id : Int64
  owner : String
  name : String
  kind : String
  path : String
}

///|
pub async fn list_garbage(client : @database.DbClient) -> Array[Garbage] {
  client
  .query_all(
    "SELECT * FROM repository_file_garbage WHERE next_attempt_at<=datetime('now') ORDER BY next_attempt_at,id LIMIT 100",
  )
  .map(row => Garbage::{
    id: row.get_name("id"),
    repository_id: row.get_name("repository_id"),
    resource_id: row.get_name("resource_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    kind: row.get_name("kind"),
    path: row.get_name("path"),
  })
}

///|
pub async fn find_garbage(
  client : @database.DbClient,
  id : Int64,
  repository_id : @domain.RepositoryId,
  resource_id : Int64,
  kind : String,
  relative : String,
  owner : String,
  name : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM repository_file_garbage WHERE id=? AND repository_id=? AND resource_id=? AND kind=? AND path=? AND owner=? AND name=?",
    params=[id, repository_id, resource_id, kind, relative, owner, name],
  )
  .map(_ => ())
}

///|
pub async fn find_git_owner(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  owner : String,
  name : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT r.id FROM repository r JOIN team t ON t.id=r.team_id WHERE r.id=? OR (t.name_key=? AND r.name=?) LIMIT 1",
    params=[repository_id, owner, name],
  )
  .map(_ => ())
}

///|
pub async fn find_resource_owner(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  resource_id : Int64,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM repository WHERE id=? UNION ALL SELECT repository_id AS id FROM repository_mirror WHERE id=? LIMIT 1",
    params=[repository_id, resource_id],
  )
  .map(_ => ())
}

///|
pub async fn delete_garbage(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute("DELETE FROM repository_file_garbage WHERE id=?", params=[id])
}

///|
pub async fn retry_garbage(
  client : @database.DbClient,
  message : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_file_garbage SET attempts=attempts+1,last_error=?,next_attempt_at=datetime('now','+1 minute') WHERE id=?",
    params=[message, id],
  )
}

///|
pub async fn defer_garbage(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE repository_file_garbage SET next_attempt_at=datetime('now','+1 second') WHERE id=?",
    params=[id],
  )
}
