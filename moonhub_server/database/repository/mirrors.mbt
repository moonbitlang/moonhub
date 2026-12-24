///|
pub struct Mirror {
  id : Int64
  url : String
  branch : String?
  public_key : String
  host_keys : String
  challenge : String?
  candidate_keys : String?
  active : Bool
  force_push : Bool
  prune : Bool
  version : Int64
  status : String
  attempts : Int64
  last_error : String
  last_success_at : String?
  next_attempt_at : String
}

///|
pub async fn list_mirrors(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[Mirror] {
  let sql =
    // language = SQL
    #|SELECT
    #|  m.id,
    #|  m.url,
    #|  m.branch,
    #|  m.host_keys,
    #|  m.active,
    #|  m.force_push,
    #|  m.prune,
    #|  m.version,
    #|  m.status,
    #|  m.attempts,
    #|  m.last_error,
    #|  m.last_success_at,
    #|  m.next_attempt_at,
    #|  COALESCE(k.public_key, '') AS public_key,
    #|  c.challenge AS challenge,
    #|  c.host_keys AS candidate_keys
    #|FROM repository_mirror m
    #|LEFT JOIN mirror_ssh_key k ON k.mirror_id = m.id
    #|LEFT JOIN mirror_host_check c ON c.mirror_id = m.id
    #|  AND c.version = m.version
    #|  AND c.url = m.url
    #|  AND c.created_at >= to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-10 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|WHERE m.repository_id = $1
    #|ORDER BY m.id
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => Mirror::{
    id: row.get_name("id"),
    url: row.get_name("url"),
    branch: row.get_name("branch"),
    public_key: row.get_name("public_key"),
    host_keys: row.get_name("host_keys"),
    challenge: row.get_name("challenge"),
    candidate_keys: row.get_name("candidate_keys"),
    active: row.get_name("active"),
    force_push: row.get_name("force_push"),
    prune: row.get_name("prune"),
    version: row.get_name("version"),
    status: row.get_name("status"),
    attempts: row.get_name("attempts"),
    last_error: row.get_name("last_error"),
    last_success_at: row.get_name("last_success_at"),
    next_attempt_at: row.get_name("next_attempt_at"),
  })
}

///|
pub struct Attempt {
  status : String
  error : String
  started_at : String
  completed_at : String?
}

///|
pub async fn mirror_history(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  id : Int64,
) -> Array[Attempt] {
  let sql =
    // language = SQL
    #|SELECT a.*
    #|FROM mirror_attempt a
    #|JOIN repository_mirror m ON m.id = a.mirror_id
    #|WHERE m.repository_id = $1
    #|  AND m.id = $2
    #|ORDER BY a.id DESC
    #|LIMIT 10
  client
  .query_all(sql, params=[repository_id.0, id])
  .map(row => Attempt::{
    status: row.get_name("status"),
    error: row.get_name("error"),
    started_at: row.get_name("started_at"),
    completed_at: row.get_name("completed_at"),
  })
}

///|
pub struct MirrorHost {
  url : String
  host_keys : String
}

///|
pub async fn mirror_host(
  client : @database.Database,
  id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> MirrorHost? {
  let sql =
    // language = SQL
    #|SELECT url, host_keys
    #|FROM repository_mirror
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND version = $3
  client
  .query_opt(sql, params=[id, repository_id.0, version])
  .map(row => MirrorHost::{
    url: row.get_name("url"),
    host_keys: row.get_name("host_keys"),
  })
}

///|
pub async fn find_key(client : @database.Database, id : Int64?) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT mirror_id
    #|FROM mirror_ssh_key
    #|WHERE mirror_id = $1
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn duplicate_destination(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  url : String,
  id : Int64?,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_mirror
    #|WHERE repository_id = $1
    #|  AND url = $2
    #|  AND id IS DISTINCT
    #|FROM $3
  tx.query_opt(sql, params=[repository_id.0, url, id]).map(_ => ())
}

///|
pub async fn mirror_ids(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Array[Identifier] {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_mirror
    #|WHERE repository_id = $1
  tx
  .query_all(sql, params=[repository_id.0])
  .map(row => Identifier::{ id: row.get_name("id"), })
}

///|
pub async fn create_mirror(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
  url : String,
  branch : String,
  active : Bool,
  force_push : Bool,
  prune : Bool,
  status : String,
  host_keys : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_mirror (
    #|  repository_id,
    #|  creator_id,
    #|  url,
    #|  branch,
    #|  active,
    #|  force_push,
    #|  prune,
    #|  status,
    #|  host_keys
    #|)
    #|VALUES ($1, $2, $3, NULLIF($4, ''), $5, $6, $7, $8, $9)
    #|RETURNING id
  tx
  .query_one(sql, params=[
    repository_id.0,
    actor_id.0,
    url,
    branch,
    active,
    force_push,
    prune,
    status,
    host_keys,
  ])
  .get_name("id")
}

///|
pub async fn update_mirror(
  tx : @database.DbTransaction,
  actor_id : @domain.UserId,
  url : String,
  branch : String,
  host_keys : String,
  active : Bool,
  force_push : Bool,
  prune : Bool,
  status : String,
  id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Identifier? {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  creator_id = $1,
    #|  url = $2,
    #|  branch = NULLIF($3, ''),
    #|  host_keys = $4,
    #|  active = $5,
    #|  force_push = $6,
    #|  prune = $7,
    #|  version = version + 1,
    #|  generation = generation + 1,
    #|  status = $8,
    #|  attempts = 0,
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  last_error = '',
    #|  lease = NULL,
    #|  locked_at = NULL
    #|WHERE id = $9
    #|  AND repository_id = $10
    #|  AND version = $11
    #|RETURNING id
  tx
  .query_opt(sql, params=[
    actor_id.0,
    url,
    branch,
    host_keys,
    active,
    force_push,
    prune,
    status,
    id,
    repository_id.0,
    version,
  ])
  .map(row => Identifier::{ id: row.get_name("id"), })
}

///|
pub struct Active {
  active : Bool
}

///|
pub async fn mirror_active(
  tx : @database.DbTransaction,
  id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Active? {
  let sql =
    // language = SQL
    #|SELECT active
    #|FROM repository_mirror
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND version = $3
  tx
  .query_opt(sql, params=[id, repository_id.0, version])
  .map(row => Active::{ active: row.get_name("active"), })
}

///|
pub async fn delete_mirror(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_mirror
    #|WHERE id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn request_sync(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  generation = generation + 1,
    #|  version = version + 1,
    #|  status = 'pending',
    #|  attempts = 0,
    #|  next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  last_error = '',
    #|  lease = NULL,
    #|  locked_at = NULL
    #|WHERE id = $1
  tx.execute(sql, params=[id])
}
