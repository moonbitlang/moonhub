///|
pub struct JobDefinition {
  key : String
  version : Int64
  priv expanded : String?
  priv workflow : String
}

///|
fn definition(row : @database.DbRow) -> JobDefinition raise {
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
    return Some(@json.from_json(@json.parse(text)))
  }
  let workflow : @workflow.Workflow = @json.from_json(
    @json.parse(self.workflow),
  )
  workflow.jobs.iter().find_first(job => job.id == self.key)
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
) -> RunningJob {
  let row = tx.query_opt(
    "\{attempt_select} WHERE a.id=? AND a.execution_id=? AND a.status='running' AND a.lease_until_ms>?3 AND a.deadline_ms>?3 AND a.cancel_at_ms IS NULL AND r.cancel_requested=0 AND \{attempt_allowed}",
    params=[attempt, execution, now],
  )
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="artifact runtime is no longer live")
  }
  {
    id: attempt,
    run_id: row.get_name("run_id"),
    repository_id: row.get_name("repository_id"),
    requested_by_user_id: row.get_name("requested_by_user_id"),
    deadline_ms: row.get_name("deadline_ms"),
    owner_name: row.get_name("owner_name"),
    repo_name: row.get_name("repo_name"),
    commit_sha: row.get_name("commit_sha"),
    definition: definition(row),
  }
}
