///|
pub async fn group_run(
  client : @database.Database,
  id : Int64,
  path : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_run
    #|WHERE merge_group_id = $1
    #|  AND workflow_path = $2
  client.query_opt(sql, params=[id, path]).map(_ => ())
}

///|
pub async fn obsolete_group_runs(
  client : @database.Database,
) -> Array[CheckRunId] {
  let sql =
    // language = SQL
    #|SELECT p.id
    #|FROM pipeline_current_run p
    #|JOIN merge_queue_group g ON g.id = p.merge_group_id
    #|WHERE g.state IN ('obsolete', 'failed')
    #|  AND p.status <> 'completed'
    #|  AND p.cancel_requested = FALSE
    #|ORDER BY p.id
    #|LIMIT 16
  client.query_all(sql).map(decode_check_run_id)
}

///|
pub struct GroupCandidate {
  id : Int64
  owner : String
  repository_name : String
  actor : String
  head_ref : String
  head_sha : String
  target_branch : String
  base_sha : String
  entry_id : Int64
}

///|
fn decode_group_candidate(row : @pgclient.Row) -> GroupCandidate raise {
  {
    id: row.get_name("id"),
    owner: row.get_name("owner"),
    repository_name: row.get_name("repository_name"),
    actor: row.get_name("actor"),
    head_ref: row.get_name("head_ref"),
    head_sha: row.get_name("head_sha"),
    target_branch: row.get_name("target_branch"),
    base_sha: row.get_name("base_sha"),
    entry_id: row.get_name("entry_id"),
  }
}

///|
pub async fn next_group(client : @database.Database) -> GroupCandidate? {
  let sql =
    // language = SQL
    #|SELECT
    #|  g.*,
    #|  COALESCE(q.queue_target_branch, m.target_branch) AS target_branch,
    #|  u.name_key AS actor,
    #|  n.name_key AS owner,
    #|  r.name AS repository_name
    #|FROM merge_queue_group g
    #|JOIN merge_queue_entry q ON q.id = g.entry_id
    #|JOIN merge_job j ON j.merge_request_id = q.merge_request_id
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|JOIN repository r ON r.id = m.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN "user" u ON u.id = j.actor_id
    #|WHERE g.state = 'pending'
    #|  AND q.active = TRUE
    #|  AND r.ready = TRUE
    #|  AND g.retry_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|ORDER BY g.retry_after, g.id
    #|LIMIT 1
  client.query_opt(sql).map(decode_group_candidate)
}

///|
pub async fn defer_group(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET retry_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 5
    #|WHERE id = $1
    #|  AND state = 'pending'
  client.execute(sql, params=[id])
}

///|
pub async fn group_current(
  client : @database.Database,
  id : Int64,
  source_id : @ids.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT g.id
    #|FROM merge_queue_group g
    #|JOIN merge_queue_entry q ON q.id = g.entry_id
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|WHERE g.id = $1
    #|  AND g.state = 'pending'
    #|  AND q.active = TRUE
    #|  AND m.repository_id = $2
  client.query_opt(sql, params=[id, source_id.0]).map(_ => ())
}

///|
let update_merge_queue_group_sql : String =
  // language = SQL
  #|UPDATE merge_queue_group
  #|SET state = 'checking',
  #|  last_error = $1
  #|WHERE id = $2
  #|  AND state = 'pending'

///|
pub async fn mark_group_started(
  tx : @database.DbTransaction,
  diagnostic : String,
  id : Int64,
) -> Int32 {
  tx.execute(update_merge_queue_group_sql, params=[diagnostic, id])
}

///|
pub async fn wake_queue_entry(
  tx : @database.DbTransaction,
  entry_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET poll_after = 0
    #|WHERE id = $1
    #|  AND active = TRUE
  tx.execute(sql, params=[entry_id])
}

///|
pub async fn fail_group(
  client : @database.Database,
  message : String,
  id : Int64,
) -> Int32 {
  client.execute(update_merge_queue_group_sql, params=[message, id])
}
