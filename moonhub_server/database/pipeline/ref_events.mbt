///|
pub struct RefCandidate {
  id : Int64
  repository_id : @ids.RepositoryId
  team_id : Int64
  owner : String
  name : String
  state : String
}

///|
fn decode_ref_candidate(row : @database.DbRow) -> RefCandidate raise {
  {
    id: row.get_name("id"),
    repository_id: row.get_name("repository_id"),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    state: row.get_name("state"),
  }
}

///|
pub async fn next_ref(client : @database.DbClient) -> RefCandidate? {
  client
  .query_opt(
    "SELECT e.id, e.state, e.repository_id, r.team_id, r.name, t.name_key AS owner FROM repository_ref_event e JOIN repository r ON r.id = e.repository_id JOIN team t ON t.id = r.team_id WHERE r.ready = 1 AND e.state IN ('prepared', 'committed', 'ready') AND e.retry_after <= CAST(strftime('%s', 'now') AS BIGINT) ORDER BY e.id LIMIT 1",
  )
  .map(decode_ref_candidate)
}

///|
pub async fn defer_ref(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE repository_ref_event SET retry_after = CAST(strftime('%s', 'now') AS BIGINT) + 30, last_error = 'Trigger processing interrupted; retrying.' WHERE id = ? AND state IN ('prepared', 'committed', 'ready')",
    params=[id],
  )
}

///|
pub struct RefEvent {
  state : String
  release_branch : String?
  pipeline_push_enabled : Bool
  actor_name : String
  new_sha : String
  reference : String
  old_sha : String
  release_payload : String?
}

///|
fn decode_ref_event(row : @database.DbRow) -> RefEvent raise {
  {
    state: row.get_name("state"),
    release_branch: row.get_name("release_branch"),
    pipeline_push_enabled: row.get_name("pipeline_push_enabled"),
    actor_name: row.get_name("actor_name"),
    new_sha: row.get_name("new_sha"),
    reference: row.get_name("reference"),
    old_sha: row.get_name("old_sha"),
    release_payload: row.get_name("release_payload"),
  }
}

///|
pub async fn ref_event(client : @database.DbClient, id : Int64) -> RefEvent {
  decode_ref_event(
    client.query_one(
      "SELECT e.*, u.name_key AS actor_name, r.pipeline_push_enabled FROM repository_ref_event e JOIN \"user\" u ON u.id = e.actor_id JOIN repository r ON r.id = e.repository_id WHERE e.id = ?",
      params=[id],
    ),
  )
}

///|
pub async fn push_run(
  client : @database.DbClient,
  id : Int64,
  path : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM pipeline_run WHERE trigger_event_id = ? AND workflow_path = ?",
    params=[id, path],
  )
  .map(_ => ())
}

///|
pub async fn release_run(
  client : @database.DbClient,
  id : Int64,
  path : String,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM pipeline_run WHERE trigger_event_id = ? AND workflow_path = ?",
    params=[id, path],
  )
  .map(_ => ())
}

///|
pub async fn fail_ref(
  client : @database.DbClient,
  error : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE repository_ref_event SET state = 'processed', last_error = ? WHERE id = ? AND state = 'ready'",
    params=[error, id],
  )
}

///|
pub async fn complete_ref(client : @database.DbClient, id : Int64) -> Int32 {
  client.execute(
    "UPDATE repository_ref_event SET retry_after = CAST(strftime('%s', 'now') AS BIGINT) + 1 WHERE id = ? AND state IN ('prepared', 'committed', 'ready')",
    params=[id],
  )
}

///|
pub async fn current_ref(
  client : @database.DbClient,
  id : Int64,
  repository_id : @ids.RepositoryId,
) -> Unit? {
  client
  .query_opt(
    "SELECT e.id FROM repository_ref_event e JOIN repository r ON r.id = e.repository_id WHERE e.id = ? AND r.id = ? AND r.ready = 1 AND e.state = 'ready' AND (e.release_branch IS NOT NULL OR r.pipeline_push_enabled = 1)",
    params=[id, repository_id],
  )
  .map(_ => ())
}
