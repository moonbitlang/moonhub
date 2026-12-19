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
  priv definition : @queries.JobDefinition
}

///|
pub fn LiveAttempt::job(self : LiveAttempt) -> @workflow.Job raise {
  guard self.definition.decode() is Some(job) else { raise InvalidRecord }
  job
}

///|
pub async fn live_attempt(
  tx : @database.DbReadSnapshot,
  attempt : AttemptId,
  execution : String,
  now : Int64,
) -> LiveAttempt {
  guard @queries.live_attempt(tx, attempt, execution, now) is Some(row) else {
    raise @domain.Unauthorized(message="artifact runtime is no longer live")
  }
  {
    id: attempt,
    run_id: row.run_id,
    repository_id: row.repository_id,
    requested_by_user_id: row.requested_by_user_id,
    deadline_ms: row.deadline_ms,
    owner_name: row.owner_name,
    repo_name: row.repo_name,
    commit_sha: row.commit_sha,
    job_key: row.definition.key,
    definition_version: row.definition.version.to_int(),
    definition: row.definition,
  }
}

///|
pub fn parse_attempt_id(value : String) -> AttemptId raise {
  AttemptId::parse(value) catch {
    _ => raise @domain.BadRequest(message="invalid attempt id")
  }
}
