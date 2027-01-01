///|
let managed_transfer_namespaces : String =
  // language = SQL
  #|SELECT n.id, n.name_key
  #|FROM namespace n
  #|JOIN "user" u ON u.id = $1
  #|  AND u.status = 'active'
  #|LEFT JOIN organization_member m ON m.organization_id = n.organization_id
  #|  AND m.user_id = u.id
  #|WHERE (u.is_site_admin = TRUE OR (n.kind = 'user' AND n.user_id = u.id) OR m.role IN ('owner', 'admin'))

///|
pub struct Team {
  id : Int64
  name_key : String
}

///|
pub async fn transfer_targets(
  client : @database.Database,
  actor_id : @domain.UserId,
  source_team_id : Int64,
) -> Array[Team] {
  let sql =
    // language = SQL
    $|\{managed_transfer_namespaces}
    #|  AND n.id <> $2
    #|ORDER BY n.name_key
  client
  .query_all(sql, params=[actor_id.0, source_team_id])
  .map(row => Team::{
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
  })
}

///|
pub struct TeamName {
  name_key : String
}

///|
pub async fn transfer_name(
  client : @database.DbReadSnapshot,
  actor_id : @domain.UserId,
  team_id : Int64,
) -> TeamName? {
  let sql =
    // language = SQL
    $|\{managed_transfer_namespaces}
    #|  AND n.id = $2
  client
  .query_opt(sql, params=[actor_id.0, team_id])
  .map(row => TeamName::{ name_key: row.get_name("name_key"), })
}

///|
pub async fn active_merge(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT j.merge_request_id
    #|FROM merge_job j
    #|JOIN merge_request m ON m.id = j.merge_request_id
    #|WHERE m.repository_id = $1
    #|  AND j.status IN ('pending', 'running')
    #|LIMIT 1
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn transfer_conflict(
  tx : @database.DbTransaction,
  target_team_id : Int64,
  name : String,
) -> Unit? {
  tx
  .query_opt(select_repository_sql, params=[target_team_id, name])
  .map(_ => ())
}

///|
pub async fn begin_transfer(
  tx : @database.DbTransaction,
  id : Int64,
  target_team_id : Int64,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_transfer (repository_id, target_namespace_id, name)
    #|VALUES ($1, $2, $3)
  tx.execute(sql, params=[id, target_team_id, name])
}

///|
pub async fn hide_repository(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = FALSE
    #|WHERE id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn finish_transfer(
  tx : @database.DbTransaction,
  target_team_id : Int64,
  id : Int64,
  source_team_id : Int64,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET
    #|  namespace_id = $1,
    #|  ready = TRUE,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
    #|  AND namespace_id = $3
    #|  AND name = $4
    #|  AND ready = FALSE
  let changed = tx.execute(sql, params=[
    target_team_id, id, source_team_id, name,
  ])
  if changed == 1 {
    ignore(
      tx.execute("DELETE FROM team_repository WHERE repository_id = $1", params=[
        id,
      ]),
    )
    ignore(
      tx.execute(
        "DELETE FROM organization_secret_repository WHERE repository_id = $1",
        params=[id],
      ),
    )
  }
  changed
}

///|
pub async fn retarget_email(
  tx : @database.DbTransaction,
  source_path : String,
  target_path : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE email_outbox
    #|SET
    #|  body = replace(
    #|    replace(body, '/' || $1 || '/issues/', '/' || $2 || '/issues/'),
    #|    '/' || $3 || '/merge-requests/',
    #|    '/' || $4 || '/merge-requests/'
    #|  )
    #|WHERE template = 'collaboration_notification'
    #|  AND status = 'pending'
    #|  AND notification_id IN (
    #|    SELECT n.id
    #|    FROM collaboration_notification n
    #|    JOIN collaboration_event e ON e.id = n.event_id
    #|    JOIN collaboration_thread t ON t.id = e.thread_id
    #|    WHERE t.repository_id = $5
    #|  )
  tx.execute(sql, params=[
    source_path, target_path, source_path, target_path, id,
  ])
}

///|
let delete_repository_transfer_sql : String =
  // language = SQL
  #|DELETE FROM repository_transfer
  #|WHERE repository_id = $1

///|
pub async fn remove_transfer(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(delete_repository_transfer_sql, params=[id])
}

///|
pub async fn pending_transfer(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  source_team_id : Int64,
  name : String,
  target_team_id : Int64,
  source_owner : String,
  target_owner : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository_transfer x
    #|JOIN repository r ON r.id = x.repository_id
    #|JOIN namespace s ON s.id = r.namespace_id
    #|JOIN namespace t ON t.id = x.target_namespace_id
    #|WHERE r.id = $1
    #|  AND r.namespace_id = $2
    #|  AND r.name = x.name
    #|  AND r.name = $3
    #|  AND r.ready = FALSE
    #|  AND x.target_namespace_id = $4
    #|  AND s.name_key = $5
    #|  AND t.name_key = $6
  client
  .query_opt(sql, params=[
    repository_id.0,
    source_team_id,
    name,
    target_team_id,
    source_owner,
    target_owner,
  ])
  .map(_ => ())
}

///|
pub async fn restore_repository(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET ready = TRUE
    #|WHERE id = $1
  tx.execute(sql, params=[repository_id.0])
}

///|
pub async fn clear_transfer(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  tx.execute(delete_repository_transfer_sql, params=[repository_id.0])
}

///|
pub struct Transfer {
  id : Int64
  team_id : Int64
  target_team_id : Int64
  source : String
  target : String
  name : String
}

///|
pub async fn transfers(
  client : @database.Database,
  after : Int64,
) -> Array[Transfer] {
  let sql =
    // language = SQL
    #|SELECT
    #|  r.id,
    #|  r.namespace_id AS team_id,
    #|  x.target_namespace_id AS target_team_id,
    #|  x.name,
    #|  s.name_key AS source,
    #|  t.name_key AS target
    #|FROM repository_transfer x
    #|JOIN repository r ON r.id = x.repository_id
    #|JOIN namespace s ON s.id = r.namespace_id
    #|JOIN namespace t ON t.id = x.target_namespace_id
    #|WHERE r.id > $1
    #|ORDER BY r.id
    #|LIMIT 20
  client
  .query_all(sql, params=[after])
  .map(row => Transfer::{
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    target_team_id: row.get_name("target_team_id"),
    source: row.get_name("source"),
    target: row.get_name("target"),
    name: row.get_name("name"),
  })
}
