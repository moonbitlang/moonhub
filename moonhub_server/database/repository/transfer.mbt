///|
let managed_transfer_namespaces : String =
  #|SELECT t.id,t.name_key FROM team t
  #|JOIN "user" u ON u.id=? AND u.status='active'
  #|LEFT JOIN team_member m ON m.team_id=t.id AND m.user_id=u.id
  #|WHERE (u.is_site_admin=1 OR m.role IN ('owner','admin'))

///|
pub struct Team {
  id : Int64
  name_key : String
}

///|
pub async fn transfer_targets(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  source_team_id : Int64,
) -> Array[Team] {
  client
  .query_all("\{managed_transfer_namespaces} AND t.id<>? ORDER BY t.name_key", params=[
    actor_id, source_team_id,
  ])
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
  client
  .query_opt("\{managed_transfer_namespaces} AND t.id=?", params=[
    actor_id, team_id,
  ])
  .map(row => TeamName::{ name_key: row.get_name("name_key"), })
}

///|
pub async fn active_merge(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit? {
  client
  .query_opt(
    "SELECT j.merge_request_id FROM merge_job j JOIN merge_request m ON m.id=j.merge_request_id WHERE m.repository_id=? AND j.status IN ('pending','running') LIMIT 1",
    params=[id],
  )
  .map(_ => ())
}

///|
pub async fn transfer_conflict(
  tx : @database.DbTransaction,
  target_team_id : Int64,
  name : String,
) -> Unit? {
  tx
  .query_opt("SELECT id FROM repository WHERE team_id=? AND name=?", params=[
    target_team_id, name,
  ])
  .map(_ => ())
}

///|
pub async fn begin_transfer(
  tx : @database.DbTransaction,
  id : Int64,
  target_team_id : Int64,
  name : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO repository_transfer(repository_id,target_team_id,name) VALUES(?,?,?)",
    params=[id, target_team_id, name],
  )
}

///|
pub async fn hide_repository(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute("UPDATE repository SET ready=0 WHERE id=?", params=[id])
}

///|
pub async fn finish_transfer(
  tx : @database.DbTransaction,
  target_team_id : Int64,
  id : Int64,
  source_team_id : Int64,
  name : String,
) -> Int32 {
  tx.execute(
    "UPDATE repository SET team_id=?,ready=1,updated_at=datetime('now') WHERE id=? AND team_id=? AND name=? AND ready=0",
    params=[target_team_id, id, source_team_id, name],
  )
}

///|
pub async fn retarget_email(
  tx : @database.DbTransaction,
  source_path : String,
  target_path : String,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE email_outbox SET body=replace(replace(body,'/'||?||'/issues/','/'||?||'/issues/'),'/'||?||'/merge-requests/','/'||?||'/merge-requests/') WHERE template='collaboration_notification' AND status='pending' AND notification_id IN (SELECT n.id FROM collaboration_notification n JOIN collaboration_event e ON e.id=n.event_id JOIN collaboration_thread t ON t.id=e.thread_id WHERE t.repository_id=?)",
    params=[source_path, target_path, source_path, target_path, id],
  )
}

///|
pub async fn remove_transfer(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute("DELETE FROM repository_transfer WHERE repository_id=?", params=[
    id,
  ])
}

///|
pub async fn pending_transfer(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  source_team_id : Int64,
  name : String,
  target_team_id : Int64,
  source_owner : String,
  target_owner : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT r.id FROM repository_transfer x JOIN repository r ON r.id=x.repository_id JOIN team s ON s.id=r.team_id JOIN team t ON t.id=x.target_team_id WHERE r.id=? AND r.team_id=? AND r.name=x.name AND r.name=? AND r.ready=0 AND x.target_team_id=? AND s.name_key=? AND t.name_key=?",
    params=[
      repository_id, source_team_id, name, target_team_id, source_owner, target_owner,
    ],
  )
  .map(_ => ())
}

///|
pub async fn restore_repository(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  tx.execute("UPDATE repository SET ready=1 WHERE id=?", params=[repository_id])
}

///|
pub async fn clear_transfer(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  tx.execute("DELETE FROM repository_transfer WHERE repository_id=?", params=[
    repository_id,
  ])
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
  client : @database.DbClient,
  after : Int64,
) -> Array[Transfer] {
  client
  .query_all(
    "SELECT r.id,r.team_id,x.target_team_id,x.name,s.name_key AS source,t.name_key AS target FROM repository_transfer x JOIN repository r ON r.id=x.repository_id JOIN team s ON s.id=r.team_id JOIN team t ON t.id=x.target_team_id WHERE r.id>? ORDER BY r.id LIMIT 20",
    params=[after],
  )
  .map(row => Transfer::{
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    target_team_id: row.get_name("target_team_id"),
    source: row.get_name("source"),
    target: row.get_name("target"),
    name: row.get_name("name"),
  })
}
