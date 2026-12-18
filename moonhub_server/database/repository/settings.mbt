///|
pub struct Access {
  id : @domain.RepositoryId
  team_id : Int64
  visibility : String
  is_site_admin : Bool
  role : String?
}

///|
pub async fn access(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  owner : String,
  name : String,
) -> Access? {
  client
  .query_opt(
    "SELECT r.id,r.team_id,r.visibility,u.is_site_admin,m.role FROM repository r JOIN team t ON t.id=r.team_id JOIN \"user\" u ON u.id=? AND u.status='active' LEFT JOIN team_member m ON m.team_id=r.team_id AND m.user_id=u.id WHERE t.name_key=? AND r.name=? AND r.ready=1",
    params=[actor_id, owner, name],
  )
  .map(row => Access::{
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    visibility: row.get_name("visibility"),
    is_site_admin: row.get_name("is_site_admin"),
    role: row.get_name("role"),
  })
}

///|
pub async fn set_visibility(
  tx : @database.DbTransaction,
  target : String,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE repository SET visibility=?, updated_at=datetime('now') WHERE id=?",
    params=[target, id],
  )
}

///|
pub async fn active_run(client : @database.DbReadSnapshot, id : Int64) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM pipeline_current_run WHERE repository_id=? AND status<>'completed' LIMIT 1",
    params=[id],
  )
  .map(_ => ())
}

///|
pub async fn syncing_mirror(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM repository_mirror WHERE repository_id=? AND status='syncing' LIMIT 1",
    params=[id],
  )
  .map(_ => ())
}

///|
pub async fn sending_webhook(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  client
  .query_opt(
    "SELECT d.id FROM webhook_delivery d JOIN repository_webhook h ON h.id=d.webhook_id WHERE h.repository_id=? AND d.status='sending' LIMIT 1",
    params=[id],
  )
  .map(_ => ())
}

///|
pub async fn sending_email(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  client
  .query_opt(
    "SELECT e.id FROM email_outbox e JOIN collaboration_notification n ON n.id=e.notification_id JOIN collaboration_event v ON v.id=n.event_id JOIN collaboration_thread t ON t.id=v.thread_id WHERE t.repository_id=? AND e.template='collaboration_notification' AND e.status='pending' AND e.locked_by IS NOT NULL AND e.locked_at>datetime('now','-5 minutes') LIMIT 1",
    params=[id],
  )
  .map(_ => ())
}

///|
pub async fn queue_git_cleanup(
  tx : @database.DbTransaction,
  id : Int64,
  owner : String,
  name : String,
  path : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path) VALUES(?,?,?,'git',?,?)",
    params=[id, owner, name, id, path],
  )
}

///|
pub async fn queue_mirror_cleanup(
  tx : @database.DbTransaction,
  owner : String,
  name : String,
  id : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO repository_file_garbage(repository_id,owner,name,kind,resource_id,path) SELECT repository_id,?,?,'mirror',id,'.mirrors/' || id FROM repository_mirror WHERE repository_id=?",
    params=[owner, name, id],
  )
}

///|
pub async fn delete_repository(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  tx.execute("DELETE FROM repository WHERE id=?", params=[id])
}

///|
pub async fn pending_cleanup(
  client : @database.DbReadSnapshot,
  owner : String,
  name : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM repository_file_garbage WHERE owner=? AND name=? AND kind='git'",
    params=[owner, name],
  )
  .map(_ => ())
}

///|
pub async fn incoming_transfer(
  client : @database.DbReadSnapshot,
  owner : String,
  name : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT x.repository_id FROM repository_transfer x JOIN team t ON t.id=x.target_team_id WHERE t.name_key=? AND x.name=?",
    params=[owner, name],
  )
  .map(_ => ())
}

///|
pub async fn access_tx(
  client : @database.DbTransaction,
  actor_id : @domain.UserId,
  owner : String,
  name : String,
) -> Access? {
  client
  .query_opt(
    "SELECT r.id,r.team_id,r.visibility,u.is_site_admin,m.role FROM repository r JOIN team t ON t.id=r.team_id JOIN \"user\" u ON u.id=? AND u.status='active' LEFT JOIN team_member m ON m.team_id=r.team_id AND m.user_id=u.id WHERE t.name_key=? AND r.name=? AND r.ready=1",
    params=[actor_id, owner, name],
  )
  .map(row => Access::{
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    visibility: row.get_name("visibility"),
    is_site_admin: row.get_name("is_site_admin"),
    role: row.get_name("role"),
  })
}
