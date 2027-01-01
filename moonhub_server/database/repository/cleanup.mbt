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
pub async fn list_garbage(client : @database.Database) -> Array[Garbage] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_file_garbage
    #|WHERE next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|ORDER BY next_attempt_at, id
    #|LIMIT 100
  client
  .query_all(sql)
  .map(row => Garbage::{
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    resource_id: row.get_name("resource_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    kind: row.get_name("kind"),
    path: row.get_name("path"),
  })
}

///|
pub async fn find_garbage(
  client : @database.Database,
  id : Int64,
  repository_id : @domain.RepositoryId,
  resource_id : Int64,
  kind : String,
  relative : String,
  owner : String,
  name : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_file_garbage
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND resource_id = $3
    #|  AND kind = $4
    #|  AND path = $5
    #|  AND owner = $6
    #|  AND name = $7
  client
  .query_opt(sql, params=[
    id,
    repository_id.0,
    resource_id,
    kind,
    relative,
    owner,
    name,
  ])
  .map(_ => ())
}

///|
pub async fn find_git_owner(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  owner : String,
  name : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.id = $1
    #|  OR (n.name_key = $2 AND r.name = $3)
    #|LIMIT 1
  client.query_opt(sql, params=[repository_id.0, owner, name]).map(_ => ())
}

///|
pub async fn find_resource_owner(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  resource_id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository
    #|WHERE id = $1
    #|UNION ALL
    #|SELECT repository_id AS id
    #|FROM repository_mirror
    #|WHERE id = $2
    #|LIMIT 1
  client.query_opt(sql, params=[repository_id.0, resource_id]).map(_ => ())
}

///|
pub async fn delete_garbage(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_file_garbage
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn retry_garbage(
  client : @database.Database,
  message : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_file_garbage
    #|SET
    #|  attempts = attempts + 1,
    #|  last_error = $1,
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '+1 minute',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $2
  client.execute(sql, params=[message, id])
}

///|
pub async fn defer_garbage(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_file_garbage
    #|SET
    #|  next_attempt_at = to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '+1 second',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE id = $1
  client.execute(sql, params=[id])
}
