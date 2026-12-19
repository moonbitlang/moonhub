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
  client
  .query_opt("SELECT * FROM \"user\" WHERE id=? AND status='active'", params=[
    creator_id,
  ])
  .map(row => Actor::{
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
  })
}

///|
pub async fn expire_attempt(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(
    "UPDATE mirror_attempt SET status='failed',error='Worker lease expired',completed_at=datetime('now') WHERE mirror_id=? AND status='syncing' AND EXISTS(SELECT 1 FROM repository_mirror WHERE id=? AND status='syncing' AND locked_at<=datetime('now','-2 hours'))",
    params=[id, id],
  )
}

///|
pub async fn expire_mirror(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(
    "UPDATE repository_mirror SET status=CASE WHEN attempts>=5 THEN 'failed' ELSE 'pending' END,lease=NULL,locked_at=NULL,last_error='Worker lease expired' WHERE id=? AND status='syncing' AND locked_at<=datetime('now','-2 hours')",
    params=[id],
  )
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
  tx
  .query_opt(
    "SELECT m.*,r.name,r.team_id,t.name_key AS owner FROM repository_mirror m JOIN repository r ON r.id=m.repository_id JOIN team t ON t.id=r.team_id WHERE m.id=? AND m.active=1 AND r.ready=1 AND m.status='pending' AND m.next_attempt_at<=datetime('now')",
    params=[id],
  )
  .map(row => PendingMirror::{
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    creator_id: row.get_name("creator_id"),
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
  tx.execute(
    "UPDATE repository_mirror SET status='syncing',attempts=attempts+1,lease=?,locked_at=datetime('now') WHERE id=?",
    params=[lease, id],
  )
}

///|
pub async fn insert_attempt(
  tx : @database.DbTransaction,
  id : Int64,
  generation : Int64,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO mirror_attempt(mirror_id,generation,status) VALUES(?,?,'syncing') RETURNING id",
    params=[id, generation],
  )
  .get_name("id")
}

///|
pub struct Key {
  private_key : String
}

///|
pub async fn private_key(client : @database.DbClient, id : Int64) -> Key? {
  client
  .query_opt("SELECT private_key FROM mirror_ssh_key WHERE mirror_id=?", params=[
    id,
  ])
  .map(row => Key::{ private_key: row.get_name("private_key"), })
}

///|
pub async fn next_mirror(client : @database.DbClient) -> Identifier? {
  client
  .query_opt(
    "SELECT id FROM repository_mirror WHERE active=1 AND ((status='pending' AND next_attempt_at<=datetime('now')) OR (status='syncing' AND locked_at<=datetime('now','-2 hours'))) ORDER BY next_attempt_at,id LIMIT 1",
  )
  .map(row => Identifier::{ id: row.get_name("id"), })
}

///|
pub async fn fail_mirror(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE repository_mirror SET status='failed',last_error='Mirror owner no longer has repository management access' WHERE id=?",
    params=[id],
  )
}

///|
pub async fn finish_attempt(
  tx : @database.DbTransaction,
  status : String,
  error : String,
  attempt_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE mirror_attempt SET status=?,error=?,completed_at=datetime('now') WHERE id=? AND status='syncing'",
    params=[status, error, attempt_id],
  )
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
  tx.execute(
    "UPDATE repository_mirror SET status=CASE WHEN generation<>? THEN 'pending' WHEN ? THEN 'succeeded' WHEN attempts>=5 THEN 'failed' ELSE 'pending' END,synced_generation=CASE WHEN ? THEN ? ELSE synced_generation END,last_success_at=CASE WHEN ? THEN datetime('now') ELSE last_success_at END,last_error=?,next_attempt_at=CASE WHEN generation<>? THEN datetime('now') ELSE datetime('now','+' || CASE attempts WHEN 1 THEN 10 WHEN 2 THEN 60 WHEN 3 THEN 300 ELSE 1800 END || ' seconds') END,lease=NULL,locked_at=NULL WHERE id=? AND lease=?",
    params=[
      generation, success, success, generation, success, error, generation, id, lease,
    ],
  )
}

///|
pub async fn prune_attempts(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(
    "DELETE FROM mirror_attempt WHERE mirror_id=? AND id NOT IN (SELECT id FROM mirror_attempt WHERE mirror_id=? ORDER BY id DESC LIMIT 50)",
    params=[id, id],
  )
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
  client : @database.DbClient,
  after : Int64,
) -> Array[Scope] {
  client
  .query_all(
    "SELECT DISTINCT r.id,r.name,r.team_id,t.name_key AS owner FROM mirror_ref_intent e JOIN repository r ON r.id=e.repository_id JOIN team t ON t.id=r.team_id WHERE e.state='prepared' AND r.id>? ORDER BY r.id LIMIT 20",
    params=[after],
  )
  .map(row => Scope::{
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  })
}
