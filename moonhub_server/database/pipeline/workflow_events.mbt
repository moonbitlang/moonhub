///|
pub struct ExistingEvent {
  priv payload_json : String
  id : Int64
}

///|
fn decode_existing_event(row : @pgclient.Row) -> ExistingEvent raise {
  { payload_json: row.get_name("payload_json"), id: row.get_name("id"), }
}

///|
pub async fn existing_event(
  c : @database.Database,
  id : @ids.RepositoryId,
  key : String,
) -> ExistingEvent? {
  let sql =
    // language = SQL
    #|SELECT id, payload_json
    #|FROM pipeline_workflow_event
    #|WHERE repository_id = $1
    #|  AND source_key = $2
  c.query_opt(sql, params=[id.0, key]).map(decode_existing_event)
}

///|
pub async fn insert_event(
  c : @database.Database,
  id : @ids.RepositoryId,
  source_id : @ids.UserId,
  key : String,
  branch : String,
  sha : String,
  payload : @database.DispatchEvent,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_workflow_event (
    #|  repository_id,
    #|  actor_id,
    #|  source_key,
    #|  event_name,
    #|  branch,
    #|  commit_sha,
    #|  payload_json
    #|)
    #|VALUES ($1, $2, $3, 'repository_dispatch', $4, $5, $6)
    #|RETURNING id
  c
  .query_one(sql, params=[
    id.0,
    source_id.0,
    key,
    branch,
    sha,
    ToJson::to_json(payload).stringify(),
  ])
  .get_name("id")
}

///|
pub struct EventCandidate {
  id : Int64
  owner : String
  repo : String
  actor : String
}

///|
fn decode_event_candidate(row : @pgclient.Row) -> EventCandidate raise {
  {
    id: row.get_name("id"),
    owner: row.get_name("owner"),
    repo: row.get_name("repo"),
    actor: row.get_name("actor"),
  }
}

///|
pub async fn next_event(c : @database.Database) -> EventCandidate? {
  let sql =
    // language = SQL
    #|SELECT e.*, n.name_key AS owner, r.name AS repo, u.name_key AS actor
    #|FROM pipeline_workflow_event e
    #|JOIN repository r ON r.id = e.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN "user" u ON u.id = e.actor_id
    #|WHERE e.state = 'pending'
    #|  AND e.retry_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|ORDER BY e.id
    #|LIMIT 1
  c.query_opt(sql).map(decode_event_candidate)
}

///|
pub async fn defer_event(c : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_workflow_event
    #|SET
    #|  retry_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 30,
    #|  last_error = 'Event processing interrupted; retrying.'
    #|WHERE id = $1
    #|  AND state = 'pending'
  c.execute(sql, params=[id])
}

///|
pub async fn defer_busy_event(c : @database.Database, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_workflow_event
    #|SET retry_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 1
    #|WHERE id = $1
    #|  AND state = 'pending'
  c.execute(sql, params=[id])
}

///|
pub struct WorkflowEvent {
  state : String
  branch : String
  priv event_name : String
  commit_sha : String?
  priv payload_json : String
}

///|
fn decode_workflow_event(row : @pgclient.Row) -> WorkflowEvent raise {
  {
    state: row.get_name("state"),
    branch: row.get_name("branch"),
    event_name: row.get_name("event_name"),
    commit_sha: row.get_name("commit_sha"),
    payload_json: row.get_name("payload_json"),
  }
}

///|
pub async fn load_event(c : @database.Database, id : Int64) -> WorkflowEvent {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_workflow_event
    #|WHERE id = $1
  decode_workflow_event(c.query_one(sql, params=[id]))
}

///|
pub async fn pin_event(
  c : @database.Database,
  sha : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_workflow_event
    #|SET commit_sha = $1
    #|WHERE id = $2
    #|  AND commit_sha IS NULL
  c.execute(sql, params=[sha, id])
}

///|
pub async fn event_run(
  c : @database.Database,
  id : Int64,
  path : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_run
    #|WHERE workflow_event_id = $1
    #|  AND workflow_path = $2
  c.query_opt(sql, params=[id, path]).map(_ => ())
}

///|
pub async fn finish_event(
  c : @database.Database,
  diagnostic : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_workflow_event
    #|SET state = 'processed',
    #|  last_error = $1
    #|WHERE id = $2
  c.execute(sql, params=[diagnostic, id])
}

///|
pub fn ExistingEvent::dispatch(
  self : ExistingEvent,
) -> @database.DispatchEvent raise {
  @json.from_json(@json.parse(self.payload_json))
}

///|
pub(all) enum WorkflowPayload {
  Completed(@database.CompletedEvent)
  Pull(@database.PullEvent)
  Dispatch(@database.DispatchEvent)
}

///|
pub fn WorkflowEvent::payload(self : WorkflowEvent) -> WorkflowPayload? raise {
  let payload = @json.parse(self.payload_json)
  match self.event_name {
    "workflow_run" => Some(Completed(@json.from_json(payload)))
    "pull_request" => Some(Pull(@json.from_json(payload)))
    "repository_dispatch" => Some(Dispatch(@json.from_json(payload)))
    _ => None
  }
}
