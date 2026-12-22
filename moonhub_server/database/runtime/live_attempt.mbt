///|
pub struct JobDefinition {
  key : String
  version : Int64
  priv expanded : String?
  priv workflow : String
}

///|
fn definition(row : @pgclient.Row) -> JobDefinition raise {
  {
    key: row.get_name("job_key"),
    version: row.get_name("definition_version"),
    expanded: row.get_name("job_definition_json"),
    workflow: row.get_name("definition_json"),
  }
}

///|
pub fn JobDefinition::decode(self : JobDefinition) -> @workflow.Job? raise {
  guard self.version == @workflow.format_version.to_int64() else { return None }
  if self.expanded is Some(text) {
    let job : @workflow.Job = @json.from_json(@json.parse(text))
    guard job.scheduled_fields is None else { return None }
    return Some(job)
  }
  let workflow : @workflow.Workflow = @json.from_json(
    @json.parse(self.workflow),
  )
  workflow.jobs
  .iter()
  .find_first(job => job.id == self.key && job.scheduled_fields is None)
}

///|
pub struct RunningJob {
  id : @ids.AttemptId
  run_id : @ids.RunId
  repository_id : @ids.RepositoryId
  requested_by_user_id : @ids.UserId
  deadline_ms : Int64
  owner_name : String
  repo_name : String
  commit_sha : String
  definition : JobDefinition
}

///|
pub async fn live_attempt(
  tx : @database.DbReadSnapshot,
  attempt : @ids.AttemptId,
  execution : String,
  now : Int64,
) -> RunningJob? {
  let sql =
    // language = SQL
    $|\{attempt_select}
    #|WHERE a.id = $1
    #|  AND a.execution_id = $2
    #|  AND a.status = 'running'
    #|  AND a.lease_until_ms > $3
    #|  AND a.deadline_ms > $3
    #|  AND a.cancel_at_ms IS NULL
    #|  AND r.cancel_requested = FALSE
    $|  AND \{attempt_allowed}
  let row = tx.query_opt(sql, params=[attempt.0, execution, now])
  guard row is Some(row) else { return None }
  Some({
    id: attempt,
    run_id: @ids.Id::new(row.get_name("run_id")),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    requested_by_user_id: @ids.Id::new(row.get_name("requested_by_user_id")),
    deadline_ms: row.get_name("deadline_ms"),
    owner_name: row.get_name("owner_name"),
    repo_name: row.get_name("repo_name"),
    commit_sha: row.get_name("commit_sha"),
    definition: definition(row),
  })
}
