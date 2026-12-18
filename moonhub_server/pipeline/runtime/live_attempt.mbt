///|
// A validated immutable view. Workflow decoding is deferred until a permission
// or claims consumer actually needs the job definition.
pub struct LiveAttempt {
  id : @ids.AttemptId
  run_id : @ids.RunId
  repository_id : @ids.RepositoryId
  requested_by_user_id : @ids.UserId
  deadline_ms : Int64
  owner_name : String
  repo_name : String
  commit_sha : String
  job_key : String
  definition_version : Int32
  priv job_definition_json : String?
  priv definition_json : String
}

///|
pub fn LiveAttempt::job(self : LiveAttempt) -> @workflow.Job raise {
  guard self.definition_version == @workflow.format_version else {
    raise InvalidRecord
  }
  if self.job_definition_json is Some(text) {
    return @json.from_json(@json.parse(text))
  }
  let definition : @workflow.Workflow = @json.from_json(
    @json.parse(self.definition_json),
  )
  guard definition.jobs.iter().find_first(job => job.id == self.job_key)
    is Some(job) else {
    raise InvalidRecord
  }
  job
}

///|
pub async fn live_attempt(
  tx : @database.DbReadSnapshot,
  attempt : AttemptId,
  execution : String,
  now : Int64,
) -> LiveAttempt {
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
    job_key: row.get_name("job_key"),
    definition_version: (row.get_name("definition_version") : Int64).to_int(),
    definition_json: row.get_name("definition_json"),
    job_definition_json: row.get_name("job_definition_json"),
  }
}

///|
pub fn parse_attempt_id(value : String) -> AttemptId raise {
  AttemptId::parse(value) catch {
    _ => raise @domain.BadRequest(message="invalid attempt id")
  }
}
