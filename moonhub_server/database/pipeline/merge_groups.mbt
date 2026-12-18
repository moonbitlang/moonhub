///|
pub async fn group_run(
  client : @database.DbClient,
  id : Int64,
  path : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM pipeline_run WHERE merge_group_id = ? AND workflow_path = ?",
    params=[id, path],
  )
  .map(_ => ())
}

///|
pub async fn obsolete_group_runs(
  client : @database.DbClient,
) -> Array[CheckRunId] {
  client
  .query_all(
    "SELECT p.id FROM pipeline_current_run p JOIN merge_queue_group g ON g.id = p.merge_group_id WHERE g.state IN ('obsolete', 'failed') AND p.status <> 'completed' AND p.cancel_requested = 0 ORDER BY p.id LIMIT 16",
  )
  .map(decode_check_run_id)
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
fn decode_group_candidate(row : @database.DbRow) -> GroupCandidate raise {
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
pub async fn next_group(client : @database.DbClient) -> GroupCandidate? {
  client
  .query_opt(
    (
      #|SELECT g.*, m.target_branch, u.name_key AS actor, t.name_key AS owner, r.name AS repository_name
      #|FROM merge_queue_group g JOIN merge_queue_entry q ON q.id = g.entry_id
      #|JOIN merge_job j ON j.merge_request_id = q.merge_request_id
      #|JOIN merge_request m ON m.id = q.merge_request_id JOIN repository r ON r.id = m.repository_id
      #|JOIN team t ON t.id = r.team_id JOIN "user" u ON u.id = j.actor_id
      #|WHERE g.state = 'pending' AND q.active = 1 AND r.ready = 1
      #|  AND g.retry_after <= CAST(strftime('%s', 'now') AS BIGINT)
      #|ORDER BY g.retry_after, g.id LIMIT 1
    ),
  )
  .map(decode_group_candidate)
}

///|
pub async fn defer_group(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE merge_queue_group SET retry_after = CAST(strftime('%s', 'now') AS BIGINT) + 5 WHERE id = ? AND state = 'pending'",
    params=[id],
  )
}

///|
pub async fn group_current(
  client : @database.DbClient,
  id : Int64,
  source_id : @ids.RepositoryId,
) -> Unit? {
  client
  .query_opt(
    "SELECT g.id FROM merge_queue_group g JOIN merge_queue_entry q ON q.id = g.entry_id JOIN merge_request m ON m.id = q.merge_request_id WHERE g.id = ? AND g.state = 'pending' AND q.active = 1 AND m.repository_id = ?",
    params=[id, source_id],
  )
  .map(_ => ())
}

///|
pub async fn group_timestamp(client : @database.DbClient) -> String {
  client
  .query_one("SELECT datetime('now') AS occurred_at")
  .get_name("occurred_at")
}

///|
pub async fn publish_group_event(
  client : @database.DbClient,
  id : @ids.RepositoryId,
  event_key : String,
  payload : String,
) -> Int32 {
  client.execute(
    "INSERT INTO webhook_event(repository_id, event_key, kind, payload) VALUES (?, ?, 'merge_group', ?) ON CONFLICT DO NOTHING",
    params=[id, event_key, payload],
  )
}

///|
pub async fn mark_group_started(
  tx : @database.DbTransaction,
  diagnostic : String,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_queue_group SET state = 'checking', last_error = ? WHERE id = ? AND state = 'pending'",
    params=[diagnostic, id],
  )
}

///|
pub async fn wake_queue_entry(
  tx : @database.DbTransaction,
  entry_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_queue_entry SET poll_after = 0 WHERE id = ? AND active = 1",
    params=[entry_id],
  )
}

///|
pub async fn fail_group(
  client : @database.DbClient,
  message : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_queue_group SET state = 'checking', last_error = ? WHERE id = ? AND state = 'pending'",
    params=[message, id],
  )
}
