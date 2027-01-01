///|
pub async fn requester(
  client : @database.Database,
  requester_id : Int64,
) -> Actor? {
  let sql =
    // language = SQL
    #|SELECT id, name_key, display_name, is_site_admin
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active'
  client
  .query_opt(sql, params=[requester_id])
  .map(row => Actor::{
    id: @ids.Id::new(row.get_name("id")),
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
  let sql =
    // language = SQL
    #|SELECT r.id
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN repository_job j ON j.repository_id = r.id
    #|WHERE r.id = $1
    #|  AND r.namespace_id = $2
    #|  AND n.name_key = $3
    #|  AND r.name = $4
    #|  AND r.ready = FALSE
    #|  AND j.status = 'running'
    #|  AND j.stage_token = $5
  client
  .query_opt(sql, params=[id, team_id, owner, name, stage_token])
  .map(_ => ())
}

///|
pub async fn publish(
  tx : @database.DbTransaction,
  branch : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET
    #|  ready = TRUE,
    #|  default_branch = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[branch, id])
}

///|
pub async fn finish_job(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET
    #|  status = 'succeeded',
    #|  stage_token = '',
    #|  last_error = NULL,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE repository_id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn has_jobs(client : @database.Database) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT repository_id
    #|FROM repository_job
    #|WHERE status IN ('pending', 'running')
    #|LIMIT 1
  client.query_opt(sql).map(_ => ())
}

///|
pub async fn next_job(client : @database.Database) -> RepositoryJob? {
  let sql =
    // language = SQL
    $|\{repository_job_select}
    #|WHERE j.status IN ('pending', 'running')
    #|ORDER BY r.id
    #|LIMIT 1
  client.query_opt(sql).map(row => decode_job(row))
}

///|
pub async fn claim_job(
  client : @database.Database,
  token : String,
  id : Int64,
  status : String,
  stage_token : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET
    #|  status = 'running',
    #|  stage_token = $1,
    #|  attempt_count = attempt_count + 1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  last_error = NULL
    #|WHERE repository_id = $2
    #|  AND status = $3
    #|  AND stage_token = $4
  client.execute(sql, params=[token, id, status, stage_token])
}

///|
pub async fn fail_job(
  client : @database.Database,
  message : String,
  id : Int64,
  status : String,
  stage_token : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_job
    #|SET
    #|  status = 'failed',
    #|  last_error = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE repository_id = $2
    #|  AND status = $3
    #|  AND stage_token = $4
  client.execute(sql, params=[message, id, status, stage_token])
}
