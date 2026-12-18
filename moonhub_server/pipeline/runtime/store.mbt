///|
#derive(Eq, Debug)
pub enum RunState {
  Queued
  Running
  Completed
}

///|
pub type JobState = @v1.JobStatus

///|
pub type Conclusion = @v1.JobConclusion

///|
#derive(Debug)
pub struct Run {
  id : @ids.RunId
  public_id : @ids.PublicRunId
  run_attempt : @ids.RunAttempt
  priv workflow_run_number : Int64?
  merge_check_id : Int64?
  repository_id : @domain.RepositoryId
  number : @ids.RunNumber
  requested_by_user_id : @domain.UserId
  workflow_path : String
  workflow_name : String
  display_title : String
  source_branch : String
  commit_sha : String
  source_ref : String
  definition_version : Int32
  workflow_source : String
  definition : @workflow.Workflow
  context : @workflow.RunContext?
  state : RunState
  conclusion : Conclusion?
  created_at : String
}

///|
pub struct CommitWorkflowRun {
  number : Int64
  workflow_name : String
  state : RunState
  conclusion : Conclusion?
}

///|
#derive(Debug)
pub struct JobRun {
  id : @ids.JobId
  run_id : @ids.RunId
  job_key : String
  state : JobState
  conclusion : Conclusion?
  attempt_id : @ids.AttemptId?
  report_revision : Int64
  actual_conclusion : Conclusion?
  scheduling_error : String
  reused_from : RunNumber?
}

///|
pub struct MergeCheckContext {
  number : Int64
  version : Int64
  source_sha : String
  target_sha : String
}

///|
pub async fn merge_check_context(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : @ids.RunNumber,
) -> MergeCheckContext? {
  let run = get_run(pool, actor, repo, number)
  pool.with_client(client => {
    client
    .query_opt(
      "SELECT m.number, c.version, v.source_sha, v.target_sha FROM pipeline_current_run p JOIN merge_check c ON c.id = p.merge_check_id JOIN merge_request m ON m.id = c.merge_request_id JOIN merge_revision v ON v.merge_request_id = c.merge_request_id AND v.version = c.version WHERE p.id = ? AND m.repository_id = p.repository_id",
      params=[run.id],
    )
    .map(row => {
      number: row.get_name("number"),
      version: row.get_name("version"),
      source_sha: row.get_name("source_sha"),
      target_sha: row.get_name("target_sha"),
    })
  })
}

///|
priv suberror InvalidRecord {
  InvalidRecord
}

///|
fn decode_run_state(status : String) -> RunState raise {
  match status {
    "queued" => Queued
    "running" => Running
    "completed" => Completed
    _ => raise InvalidRecord
  }
}

///|
fn decode_conclusion(value : String?) -> Conclusion? raise {
  value.map(v => @v1.JobConclusion::parse(v)) catch {
    _ => raise InvalidRecord
  }
}

///|
fn Run::from_row(row : @database.DbRow) -> Run raise {
  let version : Int64 = row.get_name("definition_version")
  guard version == @workflow.format_version.to_int64() else {
    raise InvalidRecord
  }
  let text : String = row.get_name("definition_json")
  let definition : @workflow.Workflow = @json.from_json(@json.parse(text))
  {
    id: row.get_name("id"),
    public_id: (row.get_name("public_run_id") : @ids.PublicRunId?).unwrap_or(
      row.get_name("id"),
    ),
    run_attempt: row.get_name("run_attempt"),
    workflow_run_number: row.get_name("workflow_run_number"),
    merge_check_id: row.get_name("merge_check_id"),
    repository_id: row.get_name("repository_id"),
    number: row.get_name("number"),
    requested_by_user_id: row.get_name("requested_by_user_id"),
    workflow_path: row.get_name("workflow_path"),
    workflow_name: row.get_name("workflow_name"),
    display_title: row.get_name("display_title"),
    source_branch: row.get_name("source_branch"),
    commit_sha: row.get_name("commit_sha"),
    source_ref: row.get_name("source_ref"),
    definition_version: version.to_int(),
    workflow_source: row.get_name("workflow_source"),
    definition,
    context: (row.get_name("context_json") : String?).map(
      @workflow.parse_run_context,
    ),
    state: decode_run_state(row.get_name("status")),
    conclusion: decode_conclusion(row.get_name("conclusion")),
    created_at: row.get_name("created_at"),
  }
}

///|
pub async fn get_run(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  number : @ids.RunNumber,
) -> Run {
  let scope = @repository.repository_scope(pool, actor, repo)
  pool.with_client(client => {
    let row = client.query_opt(
      "SELECT * FROM pipeline_current_run WHERE repository_id = ? AND number = ?",
      params=[scope.id, number],
    )
    guard row is Some(row) else {
      raise @domain.NotFound(message="pipeline run not found")
    }
    Run::from_row(row)
  })
}

///|
pub struct RunSummary {
  public_id : @ids.PublicRunId
  run_attempt : @ids.RunAttempt
  number : RunNumber
  workflow_path : String
  workflow_name : String
  source_branch : String
  commit_sha : String
  state : RunState
  conclusion : Conclusion?
  created_at : String
}

///|
pub fn Run::summary(self : Run) -> RunSummary {
  {
    public_id: self.public_id,
    run_attempt: self.run_attempt,
    number: self.number,
    workflow_path: self.workflow_path,
    workflow_name: self.workflow_name,
    source_branch: self.source_branch,
    commit_sha: self.commit_sha,
    state: self.state,
    conclusion: self.conclusion,
    created_at: self.created_at,
  }
}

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
  pool.with_client(client => {
    client
    .query_all(
      "SELECT COALESCE(public_run_id,id) AS public_id, run_attempt, number, workflow_path, workflow_name, source_branch, commit_sha, status, conclusion, created_at FROM pipeline_current_run WHERE repository_id = ? ORDER BY number DESC LIMIT 51 OFFSET ?",
      params=[scope.id, (page - 1L) * 50L],
    )
    .map(row => RunSummary::{
      public_id: row.get_name("public_id"),
      run_attempt: row.get_name("run_attempt"),
      number: row.get_name("number"),
      workflow_path: row.get_name("workflow_path"),
      workflow_name: row.get_name("workflow_name"),
      source_branch: row.get_name("source_branch"),
      commit_sha: row.get_name("commit_sha"),
      created_at: row.get_name("created_at"),
      state: decode_run_state(row.get_name("status")),
      conclusion: decode_conclusion(row.get_name("conclusion")),
    })
  })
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
    client
    .query_all(
      "SELECT * FROM pipeline_current_run WHERE repository_id = ? AND (? = '' OR status = ? OR conclusion = ?) AND (? = '' OR source_branch = ?) AND (? = '' OR workflow_path = ?) ORDER BY number DESC LIMIT 51 OFFSET ?",
      params=[
        scope.id,
        status,
        status,
        status,
        branch,
        branch,
        workflow,
        workflow,
        (page - 1L) * 50L,
      ],
    )
    .map(row => Run::from_row(row))
  })
}

///|
let commit_workflow_runs_sql =
  #|WITH runs AS (
  #|  SELECT number, workflow_name, status, conclusion,
  #|         ROW_NUMBER() OVER (PARTITION BY workflow_path ORDER BY number DESC) AS position
  #|  FROM pipeline_current_run
  #|  WHERE repository_id = ? AND (? = '' OR source_branch = ?) AND commit_sha = ? AND merge_check_id IS NULL
  #|)
  #|SELECT number, workflow_name, status, conclusion FROM runs WHERE position = 1 ORDER BY number DESC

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
    client
    .query_all(commit_workflow_runs_sql, params=[scope.id, branch, branch, sha])
    .map(row => {
      number: row.get_name("number"),
      workflow_name: row.get_name("workflow_name"),
      state: decode_run_state(row.get_name("status")),
      conclusion: decode_conclusion(row.get_name("conclusion")),
    })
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
  pool.with_client(client => {
    client
    .query_all(
      "SELECT j.*, (SELECT original.number FROM pipeline_job_reuse reuse JOIN pipeline_job source ON source.id=reuse.source_job_id JOIN pipeline_current_run original ON original.id=source.run_id WHERE reuse.job_id=j.id) AS reused_from, a.id AS attempt_id, COALESCE(report.revision, 0) AS report_revision FROM pipeline_job j LEFT JOIN pipeline_job_attempt a ON a.id=(SELECT latest.id FROM pipeline_job_attempt latest WHERE latest.job_id=j.id ORDER BY latest.number DESC LIMIT 1) LEFT JOIN pipeline_attempt_report report ON report.attempt_id=a.id WHERE j.run_id = ? ORDER BY j.ordinal",
      params=[run.id],
    )
    .map(row => {
      let status : String = row.get_name("status")
      {
        id: row.get_name("id"),
        run_id: row.get_name("run_id"),
        job_key: row.get_name("job_key"),
        state: @v1.JobStatus::parse(status) catch {
          _ => raise InvalidRecord
        },
        conclusion: decode_conclusion(row.get_name("conclusion")),
        attempt_id: row.get_name("attempt_id"),
        report_revision: row.get_name("report_revision"),
        reused_from: row.get_name("reused_from"),
        scheduling_error: row.get_name("scheduling_error"),
        actual_conclusion: decode_conclusion(
          match (row.get_name("actual_conclusion") : String?) {
            Some(value) => Some(value)
            None => row.get_name("conclusion")
          },
        ),
      }
    })
  })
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
  let select = " FROM pipeline_current_run WHERE repository_id=? AND workflow_path=? AND (?='' OR status=? OR conclusion=?) AND (?='' OR source_branch=?)"
  pool.with_client(c => {
    let count : Int64 = c
      .query_one("SELECT count(*) n" + select, params=[
        scope.id,
        workflow,
        status,
        status,
        status,
        branch,
        branch,
      ])
      .get_name("n")
    let rows = c
      .query_all(
        "SELECT *" + select + " ORDER BY number DESC LIMIT ? OFFSET ?",
        params=[
          scope.id,
          workflow,
          status,
          status,
          status,
          branch,
          branch,
          per_page,
          (page - 1L) * per_page,
        ],
      )
      .map(Run::from_row)
    (count, rows)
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
    c
    .query_all(
      "SELECT * FROM pipeline_current_run WHERE repository_id=? AND COALESCE(public_run_id,id)=? ORDER BY run_attempt DESC LIMIT 100",
      params=[run.repository_id, run.public_id],
    )
    .map(row => Run::from_row(row))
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
