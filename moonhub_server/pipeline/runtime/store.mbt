///|
pub type RunState = @v1.RunState

///|
pub type JobState = @v1.JobStatus

///|
pub type Conclusion = @v1.JobConclusion

///|
pub using @queries {type Run}

///|
pub using @queries {type CommitWorkflowRun}

///|
pub using @queries {type JobRun}

///|
pub using @queries {type MergeCheckContext}

///|
pub async fn merge_check_context(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : @ids.RunNumber,
) -> MergeCheckContext? {
  let run = get_run(pool, actor, repo, number)
  pool.with_client(client => @queries.merge_check_context(client, run.id))
}

///|
priv suberror InvalidRecord {
  InvalidRecord
}

///|
pub async fn get_run(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : @ids.RunNumber,
) -> Run {
  let scope = @repository.repository_scope(pool, actor, repo)
  guard pool.with_client(client => @queries.get_run(client, scope.id, number))
    is Some(run) else {
    raise @domain.NotFound(message="pipeline run not found")
  }
  run
}

///|
pub using @queries {type RunSummary}

///|
pub async fn list_run_summaries(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  page : Int64,
) -> Array[RunSummary] {
  guard page > 0L && page <= 100000L else {
    raise @domain.BadRequest(message="invalid page")
  }
  let scope = @repository.repository_scope(pool, actor, repo)
  pool.with_client(client => @queries.run_summaries(client, scope.id, page))
}

///|
pub async fn list_runs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  page~ : Int64 = 1L,
  status~ : String = "",
  branch~ : String = "",
  workflow~ : String = "",
) -> Array[Run] {
  guard page > 0L &&
    page <= 100000L &&
    [
      "", "queued", "running", "success", "failure", "cancelled", "timed_out", "lost",
      "skipped",
    ].contains(status) else {
    raise @domain.BadRequest(message="invalid pipeline filter or page")
  }
  let scope = @repository.repository_scope(pool, actor, repo)
  pool.with_client(client => {
    @queries.list_runs(client, scope.id, page, status, branch, workflow)
  })
}

///|
/// Latest branch run for each workflow file at this commit.
/// Pull request merge checks belong to their own revision and are excluded.
pub async fn commit_workflow_runs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  branch~ : String = "",
  sha~ : String,
) -> Array[CommitWorkflowRun] {
  let scope = @repository.repository_scope(pool, actor, repo)
  pool.with_client(client => {
    @queries.commit_workflow_runs(client, scope.id, branch, sha)
  })
}

///|
pub async fn list_jobs(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : @ids.RunNumber,
) -> Array[JobRun] {
  let run = get_run(pool, actor, repo, number)
  pool.with_client(client => @queries.list_jobs(client, run.id))
}

///|
// GitHub-compatible release automation needs bounded pagination and exact totals.
pub async fn workflow_run_history(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  workflow : String,
  page~ : Int64 = 1L,
  per_page~ : Int64 = 30L,
  status~ : String = "",
  branch~ : String = "",
) -> (Int64, Array[Run]) {
  guard page >= 1L &&
    page <= 100000L &&
    per_page >= 1L &&
    per_page <= 100L &&
    [
      "", "queued", "running", "completed", "success", "failure", "cancelled", "timed_out",
      "lost", "skipped",
    ].contains(status) else {
    raise @domain.BadRequest(
      message="invalid workflow run pagination or status",
    )
  }
  let scope = @repository.repository_scope(pool, actor, repo)
  pool.with_client(c => {
    @queries.workflow_run_history(
      c,
      scope.id,
      workflow,
      page,
      per_page,
      status,
      branch,
    )
  })
}

///|
pub async fn run_attempts(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : @ids.RunNumber,
) -> Array[Run] {
  let run = get_run(pool, actor, repo, number)
  pool.with_client(c => {
    @queries.run_attempts(c, run.repository_id, run.public_id)
  })
}

///|
pub type RunId = @ids.RunId

///|
pub type JobId = @ids.JobId

///|
pub type AttemptId = @ids.AttemptId

///|
pub type RunNumber = @ids.RunNumber
