///|
pub struct ExistingEvent {
  priv payload_json : String
  id : Int64
}

///|
fn decode_existing_event(row : @database.DbRow) -> ExistingEvent raise {
  { payload_json: row.get_name("payload_json"), id: row.get_name("id"), }
}

///|
pub async fn existing_event(
  c : @database.DbClient,
  id : @ids.RepositoryId,
  key : String,
) -> ExistingEvent? {
  c
  .query_opt(
    "SELECT id,payload_json FROM pipeline_workflow_event WHERE repository_id=? AND source_key=?",
    params=[id, key],
  )
  .map(decode_existing_event)
}

///|
pub async fn insert_event(
  c : @database.DbClient,
  id : @ids.RepositoryId,
  source_id : @ids.UserId,
  key : String,
  branch : String,
  sha : String,
  payload : @database.DispatchEvent,
) -> Int64 {
  c
  .query_one(
    "INSERT INTO pipeline_workflow_event(repository_id,actor_id,source_key,event_name,branch,commit_sha,payload_json) VALUES(?,?,?,'repository_dispatch',?,?,?) RETURNING id",
    params=[
      id,
      source_id,
      key,
      branch,
      sha,
      ToJson::to_json(payload).stringify(),
    ],
  )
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
fn decode_event_candidate(row : @database.DbRow) -> EventCandidate raise {
  {
    id: row.get_name("id"),
    owner: row.get_name("owner"),
    repo: row.get_name("repo"),
    actor: row.get_name("actor"),
  }
}

///|
pub async fn next_event(c : @database.DbClient) -> EventCandidate? {
  c
  .query_opt(
    "SELECT e.*,t.name_key AS owner,r.name AS repo,u.name_key AS actor FROM pipeline_workflow_event e JOIN repository r ON r.id=e.repository_id JOIN team t ON t.id=r.team_id JOIN \"user\" u ON u.id=e.actor_id WHERE e.state='pending' AND e.retry_after<=CAST(strftime('%s','now') AS BIGINT) ORDER BY e.id LIMIT 1",
  )
  .map(decode_event_candidate)
}

///|
pub async fn defer_event(c : @database.DbClient, id : Int64) -> Int32 {
  c.execute(
    "UPDATE pipeline_workflow_event SET retry_after=CAST(strftime('%s','now') AS BIGINT)+30,last_error='Event processing interrupted; retrying.' WHERE id=? AND state='pending'",
    params=[id],
  )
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
fn decode_workflow_event(row : @database.DbRow) -> WorkflowEvent raise {
  {
    state: row.get_name("state"),
    branch: row.get_name("branch"),
    event_name: row.get_name("event_name"),
    commit_sha: row.get_name("commit_sha"),
    payload_json: row.get_name("payload_json"),
  }
}

///|
pub async fn load_event(c : @database.DbClient, id : Int64) -> WorkflowEvent {
  decode_workflow_event(
    c.query_one("SELECT * FROM pipeline_workflow_event WHERE id=?", params=[id]),
  )
}

///|
pub async fn pin_event(
  c : @database.DbClient,
  sha : String,
  id : Int64,
) -> Int32 {
  c.execute(
    "UPDATE pipeline_workflow_event SET commit_sha=? WHERE id=? AND commit_sha IS NULL",
    params=[sha, id],
  )
}

///|
pub async fn event_run(
  c : @database.DbClient,
  id : Int64,
  path : String,
) -> Unit? {
  c
  .query_opt(
    "SELECT id FROM pipeline_run WHERE workflow_event_id=? AND workflow_path=?",
    params=[id, path],
  )
  .map(_ => ())
}

///|
pub async fn finish_event(
  c : @database.DbClient,
  diagnostic : String,
  id : Int64,
) -> Int32 {
  c.execute(
    "UPDATE pipeline_workflow_event SET state='processed',last_error=? WHERE id=?",
    params=[diagnostic, id],
  )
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
pub fn WorkflowEvent::payload(self : WorkflowEvent) -> WorkflowPayload raise {
  let payload = @json.parse(self.payload_json)
  match self.event_name {
    "workflow_run" => Completed(@json.from_json(payload))
    "pull_request" => Pull(@json.from_json(payload))
    "repository_dispatch" => Dispatch(@json.from_json(payload))
    _ => raise @domain.BadRequest(message="unknown workflow event")
  }
}
