///|
pub async fn mark_merged(
  tx : @database.DbTransaction,
  sha : String,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  status = 'merged',
    #|  merged_sha = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
    #|  AND status <> 'merged'
  tx.execute(sql, params=[sha, merge_id])
}

///|
pub async fn succeed_job(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_job
    #|SET
    #|  status = 'succeeded',
    #|  last_error = NULL,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_request_id = $1
  tx.execute(sql, params=[merge_id])
}

///|
pub async fn merge_group(
  tx : @database.DbTransaction,
  sha : String,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET state = 'merged'
    #|WHERE head_sha = $1
    #|  AND state IN ('pending', 'checking', 'obsolete')
    #|  AND id IN (
    #|    SELECT batch_group_id
    #|    FROM merge_queue_entry
    #|    WHERE merge_request_id = $2
    #|      AND active = TRUE
    #|  )
  tx.execute(sql, params=[sha, merge_id])
}

///|
pub async fn leave_queue(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET active = FALSE
    #|WHERE merge_request_id = $1
    #|  AND active = TRUE
  tx.execute(sql, params=[merge_id])
}

///|
pub async fn poll_branch(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Int32 {
  tx.execute(wake_merge_queue_sql, params=[repository_id.0, target])
}

///|
pub async fn closing_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  number : Int64,
) -> Identifier? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM issue
    #|WHERE repository_id = $1
    #|  AND number = $2
    #|  AND status = 'open'
  tx.query_opt(sql, params=[repository_id.0, number]).map(decode_identifier)
}

///|
pub async fn close_issue(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE issue
    #|SET
    #|  status = 'closed',
    #|  closed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|  edit_version = edit_version + 1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND status = 'open'
  tx.execute(sql, params=[id])
}

///|
pub async fn record_close(
  tx : @database.DbTransaction,
  id : Int64,
  actor_id : @domain.UserId,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES ($1, $2, 'close', $3)
  tx.execute(sql, params=[id, actor_id.0, body])
}

///|
pub struct ActorName {
  name_key : String
}

///|
fn decode_actorname(row : @pgclient.Row) -> ActorName raise {
  { name_key: row.get_name("name_key"), }
}

///|
pub async fn actor_name(
  client : @database.Database,
  actor_id : @domain.UserId,
) -> ActorName? {
  let sql =
    // language = SQL
    #|SELECT name_key
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active'
  client.query_opt(sql, params=[actor_id.0]).map(decode_actorname)
}

///|
pub async fn save_result(
  client : @database.Database,
  result : String,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_job
    #|SET
    #|  result_sha = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_request_id = $2
  client.execute(sql, params=[result, merge_id])
}

///|
pub struct Job {
  repository_id : @domain.RepositoryId
  team_id : Int64
  owner : String
  name : String
  number : Int64
}

///|
fn decode_job(row : @pgclient.Row) -> Job raise {
  {
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    number: row.get_name("number"),
  }
}

///|
pub async fn next_job(client : @database.Database) -> Job? {
  let sql =
    // language = SQL
    #|SELECT
    #|  j.merge_request_id,
    #|  j.actor_id,
    #|  j.version,
    #|  r.id AS repository_id,
    #|  r.team_id,
    #|  r.name,
    #|  t.name_key AS owner,
    #|  m.number
    #|FROM merge_job AS j
    #|JOIN merge_request AS m ON m.id = j.merge_request_id
    #|JOIN repository AS r ON r.id = m.repository_id
    #|JOIN team AS t ON t.id = r.team_id
    #|WHERE j.status IN ('pending', 'running')
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM merge_queue_entry q
    #|    WHERE q.merge_request_id = j.merge_request_id
    #|      AND q.active = TRUE
    #|  )
    #|ORDER BY j.updated_at, j.merge_request_id
    #|LIMIT 1
  client.query_opt(sql).map(decode_job)
}

///|
pub struct JobState {
  actor_id : @domain.UserId
  version : Int64
  result_sha : String
}

///|
fn decode_jobstate(row : @pgclient.Row) -> JobState raise {
  {
    actor_id: @ids.Id::new(row.get_name("actor_id")),
    version: row.get_name("version"),
    result_sha: row.get_name("result_sha"),
  }
}

///|
pub async fn job(client : @database.Database, merge_id : Int64) -> JobState? {
  let sql =
    // language = SQL
    #|SELECT actor_id, version, COALESCE(result_sha, '') AS result_sha
    #|FROM merge_job
    #|WHERE merge_request_id = $1
  client.query_opt(sql, params=[merge_id]).map(decode_jobstate)
}

///|
pub async fn run_job(client : @database.Database, merge_id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_job
    #|SET
    #|  status = 'running',
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_request_id = $1
  client.execute(sql, params=[merge_id])
}

///|
pub struct Saved {
  result_sha : String
}

///|
fn decode_saved(row : @pgclient.Row) -> Saved raise {
  { result_sha: row.get_name("result_sha"), }
}

///|
pub async fn job_result(
  client : @database.Database,
  merge_id : Int64,
) -> Saved? {
  let sql =
    // language = SQL
    #|SELECT COALESCE(result_sha, '') AS result_sha
    #|FROM merge_job
    #|WHERE merge_request_id = $1
  client.query_opt(sql, params=[merge_id]).map(decode_saved)
}

///|
pub async fn fail_job(
  tx : @database.DbTransaction,
  message : String,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_job
    #|SET
    #|  status = 'failed',
    #|  last_error = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_request_id = $2
    #|  AND status IN ('pending', 'running')
  tx.execute(sql, params=[message, merge_id])
}
