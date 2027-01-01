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
fn decode_ref_candidate(row : @pgclient.Row) -> RefCandidate raise {
  {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    state: row.get_name("state"),
  }
}

///|
pub async fn next_ref(client : @database.Database) -> RefCandidate? {
  let sql =
    // language = SQL
    #|SELECT e.id, e.state, e.repository_id, r.namespace_id AS team_id, r.name, n.name_key AS owner
    #|FROM repository_ref_event e
    #|JOIN repository r ON r.id = e.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|  AND e.state IN ('prepared', 'committed', 'ready')
    #|  AND e.retry_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|ORDER BY e.id
    #|LIMIT 1
  client.query_opt(sql).map(decode_ref_candidate)
}

///|
pub async fn defer_ref(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_event
    #|SET
    #|  retry_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 30,
    #|  last_error = 'Trigger processing interrupted; retrying.'
    #|WHERE id = $1
    #|  AND state IN ('prepared', 'committed', 'ready')
  client.execute(sql, params=[id])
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
  priv release_payload : String?
}

///|
fn decode_ref_event(row : @pgclient.Row) -> RefEvent raise {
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
pub async fn ref_event(client : @database.Database, id : Int64) -> RefEvent {
  let sql =
    // language = SQL
    #|SELECT e.*, u.name_key AS actor_name,
    #|  r.pipeline_push_enabled
    #|FROM repository_ref_event e
    #|JOIN "user" u ON u.id = e.actor_id
    #|JOIN repository r ON r.id = e.repository_id
    #|WHERE e.id = $1
  decode_ref_event(client.query_one(sql, params=[id]))
}

///|
pub async fn triggered_run(
  client : @database.Database,
  id : Int64,
  path : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_run
    #|WHERE trigger_event_id = $1
    #|  AND workflow_path = $2
  client.query_opt(sql, params=[id, path]).map(_ => ())
}

///|
pub async fn fail_ref(
  client : @database.Database,
  error : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_event
    #|SET state = 'processed',
    #|  last_error = $1
    #|WHERE id = $2
    #|  AND state = 'ready'
  client.execute(sql, params=[error, id])
}

///|
pub async fn complete_ref(client : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_event
    #|SET retry_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 1
    #|WHERE id = $1
    #|  AND state IN ('prepared', 'committed', 'ready')
  client.execute(sql, params=[id])
}

///|
pub async fn current_ref(
  client : @database.Database,
  id : Int64,
  repository_id : @ids.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT e.id
    #|FROM repository_ref_event e
    #|JOIN repository r ON r.id = e.repository_id
    #|WHERE e.id = $1
    #|  AND r.id = $2
    #|  AND r.ready = TRUE
    #|  AND e.state = 'ready'
    #|  AND (e.release_branch IS NOT NULL OR r.pipeline_push_enabled = TRUE)
  client.query_opt(sql, params=[id, repository_id.0]).map(_ => ())
}

///|
pub fn RefEvent::publication(
  self : RefEvent,
) -> @release_model.ReleasePublication? raise {
  self.release_payload.map(text => @json.from_json(@json.parse(text)))
}
