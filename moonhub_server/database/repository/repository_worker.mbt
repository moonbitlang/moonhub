///|
pub async fn requester(
  client : @database.DbClient,
  requester_id : Int64,
) -> Actor? {
  client
  .query_opt(
    "SELECT id, name_key, display_name, is_site_admin FROM \"user\" WHERE id = ? AND status = 'active'",
    params=[requester_id],
  )
  .map(row => Actor::{
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
  })
}

///|
pub async fn running_job(
  client : @database.DbReadSnapshot,
  id : Int64,
  team_id : Int64,
  owner : String,
  name : String,
  stage_token : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT r.id FROM repository r JOIN team t ON t.id=r.team_id JOIN repository_job j ON j.repository_id=r.id WHERE r.id=? AND r.team_id=? AND t.name_key=? AND r.name=? AND r.ready=0 AND j.status='running' AND j.stage_token=?",
    params=[id, team_id, owner, name, stage_token],
  )
  .map(_ => ())
}

///|
pub async fn publish(
  tx : @database.DbTransaction,
  branch : String,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE repository SET ready = 1, default_branch = ?, updated_at = datetime('now') WHERE id = ?",
    params=[branch, id],
  )
}

///|
pub async fn finish_job(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(
    "UPDATE repository_job SET status = 'succeeded', stage_token = '', last_error = NULL, updated_at = datetime('now') WHERE repository_id = ?",
    params=[id],
  )
}

///|
pub async fn has_jobs(client : @database.DbClient) -> Unit? {
  client
  .query_opt(
    "SELECT repository_id FROM repository_job WHERE status IN ('pending', 'running') LIMIT 1",
  )
  .map(_ => ())
}

///|
pub async fn next_job(client : @database.DbClient) -> RepositoryJob? {
  client
  .query_opt(
    "\{repository_job_select} WHERE j.status IN ('pending', 'running') ORDER BY r.id LIMIT 1",
  )
  .map(row => decode_job(row))
}

///|
pub async fn claim_job(
  client : @database.DbClient,
  token : String,
  id : Int64,
  status : String,
  stage_token : String,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET status = 'running', stage_token = ?, attempt_count = attempt_count + 1, updated_at = datetime('now'), last_error = NULL WHERE repository_id = ? AND status = ? AND stage_token = ?",
    params=[token, id, status, stage_token],
  )
}

///|
pub async fn fail_job(
  client : @database.DbClient,
  message : String,
  id : Int64,
  status : String,
  stage_token : String,
) -> Int32 {
  client.execute(
    "UPDATE repository_job SET status = 'failed', last_error = ?, updated_at = datetime('now') WHERE repository_id = ? AND status=? AND stage_token=?",
    params=[message, id, status, stage_token],
  )
}
