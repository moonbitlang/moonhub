///|
pub struct Actor {
  id : @domain.UserId
  name_key : String
  display_name : String
  is_site_admin : Bool
}

///|
pub async fn mirror_actor(
  client : @database.DbReadSnapshot,
  creator_id : @domain.UserId,
) -> Actor? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active'
  client
  .query_opt(sql, params=[creator_id.0])
  .map(row => Actor::{
    id: @ids.Id::new(row.get_name("id")),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
  })
}

///|
pub async fn expire_attempt(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE mirror_attempt
    #|SET
    #|  status = 'failed',
    #|  error = 'Worker lease expired',
    #|  completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE mirror_id = $1
    #|  AND status = 'syncing'
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM repository_mirror
    #|    WHERE id = $2
    #|      AND status = 'syncing'
    #|      AND locked_at <= to_char(
    #|        clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 hours',
    #|        'YYYY-MM-DD HH24:MI:SS'
    #|      )
    #|  )
  tx.execute(sql, params=[id, id])
}

///|
pub async fn expire_mirror(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  status = CASE WHEN attempts >= 5 THEN 'failed' ELSE 'pending' END,
    #|  lease = NULL,
    #|  locked_at = NULL,
    #|  last_error = 'Worker lease expired'
    #|WHERE id = $1
    #|  AND status = 'syncing'
    #|  AND locked_at <= to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 hours',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
  tx.execute(sql, params=[id])
}

///|
pub struct PendingMirror {
  owner : String
  name : String
  creator_id : @domain.UserId
  generation : Int64
  url : String
  branch : String?
  host_keys : String
  force_push : Bool
  prune : Bool
}

///|
pub async fn pending_mirror(
  tx : @database.DbTransaction,
  id : Int64,
) -> PendingMirror? {
  let sql =
    // language = SQL
    #|SELECT m.*, r.name, r.namespace_id AS team_id, n.name_key AS owner
    #|FROM repository_mirror m
    #|JOIN repository r ON r.id = m.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE m.id = $1
    #|  AND m.active = TRUE
    #|  AND r.ready = TRUE
    #|  AND m.status = 'pending'
    #|  AND m.next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|FOR KEY SHARE OF r FOR UPDATE OF m
  tx
  .query_opt(sql, params=[id])
  .map(row => PendingMirror::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    creator_id: @ids.Id::new(row.get_name("creator_id")),
    generation: row.get_name("generation"),
    url: row.get_name("url"),
    branch: row.get_name("branch"),
    host_keys: row.get_name("host_keys"),
    force_push: row.get_name("force_push"),
    prune: row.get_name("prune"),
  })
}

///|
pub async fn start_mirror(
  tx : @database.DbTransaction,
  lease : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  status = 'syncing',
    #|  attempts = attempts + 1,
    #|  lease = $1,
    #|  locked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[lease, id])
}

///|
pub async fn insert_attempt(
  tx : @database.DbTransaction,
  id : Int64,
  generation : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO mirror_attempt (mirror_id, generation, status)
    #|VALUES ($1, $2, 'syncing')
    #|RETURNING id
  tx.query_one(sql, params=[id, generation]).get_name("id")
}

///|
pub struct Key {
  private_key : String
}

///|
pub async fn private_key(client : @database.Database, id : Int64) -> Key? {
  let sql =
    // language = SQL
    #|SELECT private_key
    #|FROM mirror_ssh_key
    #|WHERE mirror_id = $1
  client
  .query_opt(sql, params=[id])
  .map(row => Key::{ private_key: row.get_name("private_key"), })
}

///|
pub async fn next_mirror(client : @database.Database) -> Identifier? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_mirror
    #|WHERE active = TRUE
    #|  AND (
    #|    (
    #|      status = 'pending'
    #|      AND next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    )
    #|    OR (
    #|      status = 'syncing'
    #|      AND locked_at <= to_char(
    #|        clock_timestamp() AT TIME ZONE 'UTC' + interval '-2 hours',
    #|        'YYYY-MM-DD HH24:MI:SS'
    #|      )
    #|    )
    #|  )
    #|ORDER BY next_attempt_at, id
    #|LIMIT 1
  client.query_opt(sql).map(row => Identifier::{ id: row.get_name("id"), })
}

///|
pub async fn fail_mirror(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  status = 'failed',
    #|  last_error = 'Mirror owner no longer has repository management access'
    #|WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn finish_attempt(
  tx : @database.DbTransaction,
  status : String,
  error : String,
  attempt_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE mirror_attempt
    #|SET
    #|  status = $1,
    #|  error = $2,
    #|  completed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
    #|  AND status = 'syncing'
  tx.execute(sql, params=[status, error, attempt_id])
}

///|
pub async fn finish_mirror(
  tx : @database.DbTransaction,
  generation : Int64,
  success : Bool,
  error : String,
  id : Int64,
  lease : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_mirror
    #|SET
    #|  status = CASE
    #|    WHEN generation <> $1 THEN 'pending'
    #|    WHEN $2 THEN 'succeeded'
    #|    WHEN attempts >= 5 THEN 'failed'
    #|    ELSE 'pending'
    #|  END,
    #|  synced_generation = CASE WHEN $3 THEN $4 ELSE synced_generation END,
    #|  last_success_at = CASE
    #|    WHEN $5 THEN to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    ELSE last_success_at
    #|  END,
    #|  last_error = $6,
    #|  next_attempt_at = CASE
    #|    WHEN generation <> $7 THEN to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    ELSE to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + (CASE attempts WHEN 1 THEN 10 WHEN 2 THEN 60 WHEN 3 THEN 300 ELSE 1800 END) * interval '1 second',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  END,
    #|  lease = NULL,
    #|  locked_at = NULL
    #|WHERE id = $8
    #|  AND lease = $9
  tx.execute(sql, params=[
    generation, success, success, generation, success, error, generation, id, lease,
  ])
}

///|
pub async fn prune_attempts(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM mirror_attempt
    #|WHERE mirror_id = $1
    #|  AND id NOT IN (
    #|    SELECT id
    #|    FROM mirror_attempt
    #|    WHERE mirror_id = $2
    #|    ORDER BY id DESC
    #|    LIMIT 50
    #|  )
  tx.execute(sql, params=[id, id])
}

///|
pub struct Scope {
  id : @domain.RepositoryId
  team_id : Int64
  owner : String
  name : String
}

///|
pub async fn mirror_scopes(
  client : @database.Database,
  after : Int64,
) -> Array[Scope] {
  let sql =
    // language = SQL
    #|SELECT DISTINCT r.id, r.name, r.namespace_id AS team_id, n.name_key AS owner
    #|FROM mirror_ref_intent e
    #|JOIN repository r ON r.id = e.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE e.state = 'prepared'
    #|  AND r.id > $1
    #|ORDER BY r.id
    #|LIMIT 20
  client
  .query_all(sql, params=[after])
  .map(row => Scope::{
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}
