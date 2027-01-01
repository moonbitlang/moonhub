///|
pub struct Access {
  id : @domain.RepositoryId
  team_id : Int64
  visibility : String
  is_site_admin : Bool
  role : String?
  collaborator_role : String?
}

///|
let select_repository_access_sql : String =
  // language = SQL
  #|SELECT
  #|  r.id,
  #|  r.namespace_id AS team_id,
  #|  r.visibility,
  #|  u.is_site_admin,
  #|  CASE
  #|    WHEN n.kind = 'user' AND n.user_id = u.id THEN 'owner'
  #|    WHEN m.role IN ('owner', 'admin') THEN m.role
  #|    WHEN m.role = 'member' AND o.default_repo_permission = 'write' THEN 'member'
  #|    ELSE NULL
  #|  END AS role,
  #|  CASE GREATEST(
  #|    CASE rc.role WHEN 'maintain' THEN 3 WHEN 'write' THEN 2 WHEN 'read' THEN 1 ELSE 0 END,
  #|    COALESCE((
  #|      SELECT MAX(CASE tr.role WHEN 'maintain' THEN 3 WHEN 'write' THEN 2 WHEN 'read' THEN 1 ELSE 0 END)
  #|      FROM team_member tm
  #|      JOIN team_repository tr
  #|        ON tr.team_id = tm.team_id
  #|       AND tr.organization_id = tm.organization_id
  #|      WHERE tm.organization_id = n.organization_id
  #|        AND tm.user_id = u.id
  #|        AND tr.repository_id = r.id
  #|    ), 0),
  #|    CASE WHEN m.role = 'member' AND o.default_repo_permission = 'read' THEN 1 ELSE 0 END
  #|  )
  #|    WHEN 3 THEN 'maintain'
  #|    WHEN 2 THEN 'write'
  #|    WHEN 1 THEN 'read'
  #|    ELSE NULL
  #|  END AS collaborator_role
  #|FROM repository r
  #|JOIN namespace n ON n.id = r.namespace_id
  #|JOIN "user" u ON u.id = $1
  #|  AND u.status = 'active'
  #|LEFT JOIN organization o ON o.id = n.organization_id
  #|LEFT JOIN organization_member m ON m.organization_id = n.organization_id
  #|  AND m.user_id = u.id
  #|LEFT JOIN repository_collaborator rc ON rc.repository_id = r.id
  #|  AND rc.user_id = u.id
  #|WHERE n.name_key = $2
  #|  AND r.name = $3
  #|  AND r.ready = TRUE

///|
pub async fn access(
  client : @database.Database,
  actor_id : @domain.UserId,
  owner : String,
  name : String,
) -> Access? {
  client
  .query_opt(select_repository_access_sql, params=[actor_id.0, owner, name])
  .map(row => Access::{
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    visibility: row.get_name("visibility"),
    is_site_admin: row.get_name("is_site_admin"),
    role: row.get_name("role"),
    collaborator_role: row.get_name("collaborator_role"),
  })
}

///|
pub async fn set_visibility(
  tx : @database.DbTransaction,
  target : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET
    #|  visibility = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[target, id])
}

///|
pub async fn active_run(client : @database.DbReadSnapshot, id : Int64) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND status <> 'completed'
    #|LIMIT 1
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn syncing_mirror(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_mirror
    #|WHERE repository_id = $1
    #|  AND status = 'syncing'
    #|LIMIT 1
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn sending_webhook(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT d.id
    #|FROM webhook_delivery d
    #|JOIN repository_webhook h ON h.id = d.webhook_id
    #|WHERE h.repository_id = $1
    #|  AND d.status = 'sending'
    #|LIMIT 1
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn sending_email(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT e.id
    #|FROM email_outbox e
    #|JOIN collaboration_notification n ON n.id = e.notification_id
    #|JOIN collaboration_event v ON v.id = n.event_id
    #|JOIN collaboration_thread t ON t.id = v.thread_id
    #|WHERE t.repository_id = $1
    #|  AND e.template = 'collaboration_notification'
    #|  AND e.status = 'pending'
    #|  AND e.locked_by IS NOT NULL
    #|  AND e.locked_at > to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + interval '-5 minutes',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|LIMIT 1
  client.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn queue_git_cleanup(
  tx : @database.DbTransaction,
  id : Int64,
  owner : String,
  name : String,
  path : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path)
    #|VALUES ($1, $2, $3, 'git', $4, $5)
  tx.execute(sql, params=[id, owner, name, id, path])
}

///|
pub async fn queue_mirror_cleanup(
  tx : @database.DbTransaction,
  owner : String,
  name : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_file_garbage (repository_id, owner, name, kind, resource_id, path)
    #|SELECT repository_id, $1, $2, 'mirror', id,
    #|  '.mirrors/' || id
    #|FROM repository_mirror
    #|WHERE repository_id = $3
  tx.execute(sql, params=[owner, name, id])
}

///|
pub async fn delete_repository(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository
    #|WHERE id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn pending_cleanup(
  client : @database.DbReadSnapshot,
  owner : String,
  name : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_file_garbage
    #|WHERE owner = $1
    #|  AND name = $2
    #|  AND kind = 'git'
  client.query_opt(sql, params=[owner, name]).map(_ => ())
}

///|
pub async fn incoming_transfer(
  client : @database.DbReadSnapshot,
  owner : String,
  name : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT x.repository_id
    #|FROM repository_transfer x
    #|JOIN namespace n ON n.id = x.target_namespace_id
    #|WHERE n.name_key = $1
    #|  AND x.name = $2
  client.query_opt(sql, params=[owner, name]).map(_ => ())
}

///|
pub async fn access_tx(
  client : @database.DbTransaction,
  actor_id : @domain.UserId,
  owner : String,
  name : String,
  exclusive~ : Bool = false,
) -> Access? {
  let membership =
    // language = SQL
    #|SELECT m.role FROM organization_member m JOIN namespace n ON n.organization_id=m.organization_id
    #|WHERE n.name_key=$1 AND m.user_id=$2 FOR SHARE OF m
  let mode = if exclusive { "UPDATE" } else { "KEY SHARE" }
  let sql =
    // language = SQL
    $|\{select_repository_access_sql}
    $|FOR \{mode} OF r FOR SHARE OF u, n
  if exclusive {
    client.lock(RepositoryName(owner + "/" + name))
  }
  ignore(client.query_opt(membership, params=[owner, actor_id.0]))
  client
  .query_opt(sql, params=[actor_id.0, owner, name])
  .map(row => Access::{
    id: @ids.Id::new(row.get_name("id")),
    team_id: row.get_name("team_id"),
    visibility: row.get_name("visibility"),
    is_site_admin: row.get_name("is_site_admin"),
    role: row.get_name("role"),
    collaborator_role: row.get_name("collaborator_role"),
  })
}
