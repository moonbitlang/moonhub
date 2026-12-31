///|
pub type RunState = @v1.RunState

///|
pub type JobState = @v1.JobStatus

///|
pub type Conclusion = @v1.JobConclusion

///|
priv suberror InvalidRecord {
  InvalidRecord
}

///|
pub type RunId = @ids.RunId

///|
pub type JobId = @ids.JobId

///|
pub type AttemptId = @ids.AttemptId

///|
pub type RunNumber = @ids.RunNumber

///|
#derive(Debug)
pub struct Run {
  id : @ids.RunId
  public_id : @ids.PublicRunId
  run_attempt : @ids.RunAttempt
  workflow_run_number : Int64?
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
  created_at : String
}

///|
pub struct CommitWorkflowRun {
  number : Int64
  workflow_name : String
  state : RunState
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
  merge_base_sha : String
  target_branch : String
  source_sha : String
  target_sha : String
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
  created_at : String
}

///|
fn decode_run_state(status : String, conclusion : String?) -> RunState raise {
  match (status, conclusion) {
    ("queued", None) => Queued
    ("running", None) => Running
    ("completed", Some(value)) => Completed(@v1.RunConclusion::parse(value))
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
fn Run::from_row(row : @pgclient.Row) -> Run raise {
  let version : Int64 = row.get_name("definition_version")
  guard version == @workflow.format_version.to_int64() else {
    raise InvalidRecord
  }
  let text : String = row.get_name("definition_json")
  let definition : @workflow.Workflow = @json.from_json(@json.parse(text))
  {
    id: @ids.Id::new(row.get_name("id")),
    public_id: (
      match (row.get_name("public_run_id") : Int64?) {
        Some(n) => Some(@ids.Id::new(n))
        None => None
      } : @ids.PublicRunId?).unwrap_or(@ids.Id::new(row.get_name("id"))),
    run_attempt: @ids.Id::new(row.get_name("run_attempt")),
    workflow_run_number: row.get_name("workflow_run_number"),
    merge_check_id: row.get_name("merge_check_id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    number: @ids.Id::new(row.get_name("number")),
    requested_by_user_id: @ids.Id::new(row.get_name("requested_by_user_id")),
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
    state: decode_run_state(row.get_name("status"), row.get_name("conclusion")),
    created_at: row.get_name("created_at"),
  }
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
    created_at: self.created_at,
  }
}

///|
pub async fn merge_check_context(
  client : @database.Database,
  run_id : RunId,
) -> MergeCheckContext? {
  let sql =
    // language = SQL
    #|SELECT m.number, c.head_sha AS source_sha, c.target_sha, c.target_branch, c.merge_base_sha
    #|FROM pipeline_current_run p
    #|JOIN merge_check c ON c.id = p.merge_check_id
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|WHERE p.id = $1
    #|  AND m.repository_id = p.repository_id
  client
  .query_opt(sql, params=[run_id.0])
  .map(row => {
    number: row.get_name("number"),
    merge_base_sha: row.get_name("merge_base_sha"),
    target_branch: row.get_name("target_branch"),
    source_sha: row.get_name("source_sha"),
    target_sha: row.get_name("target_sha"),
  })
}

///|
pub async fn get_run(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  number : RunNumber,
) -> Run? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND number = $2
  let row = client.query_opt(sql, params=[repository_id.0, number.0])
  guard row is Some(row) else { return None }
  Some(Run::from_row(row))
}

///|
pub async fn run_summaries(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  page : Int64,
) -> Array[RunSummary] {
  let sql =
    // language = SQL
    #|SELECT
    #|  COALESCE(public_run_id, id) AS public_id,
    #|  run_attempt,
    #|  number,
    #|  workflow_path,
    #|  workflow_name,
    #|  source_branch,
    #|  commit_sha,
    #|  status,
    #|  conclusion,
    #|  created_at
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|ORDER BY number DESC
    #|LIMIT 51
    #|OFFSET $2
  client
  .query_all(sql, params=[repository_id.0, (page - 1L) * 50L])
  .map(row => RunSummary::{
    public_id: @ids.Id::new(row.get_name("public_id")),
    run_attempt: @ids.Id::new(row.get_name("run_attempt")),
    number: @ids.Id::new(row.get_name("number")),
    workflow_path: row.get_name("workflow_path"),
    workflow_name: row.get_name("workflow_name"),
    source_branch: row.get_name("source_branch"),
    commit_sha: row.get_name("commit_sha"),
    created_at: row.get_name("created_at"),
    state: decode_run_state(row.get_name("status"), row.get_name("conclusion")),
  })
}

///|
pub async fn list_runs(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  page : Int64,
  status : String,
  branch : String,
  workflow : String,
) -> Array[Run] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND ($2 = '' OR status = $3 OR conclusion = $4)
    #|  AND ($5 = '' OR source_branch = $6)
    #|  AND ($7 = '' OR workflow_path = $8)
    #|ORDER BY number DESC
    #|LIMIT 51
    #|OFFSET $9
  client
  .query_all(sql, params=[
    repository_id.0,
    status,
    status,
    status,
    branch,
    branch,
    workflow,
    workflow,
    (page - 1L) * 50L,
  ])
  .map(row => Run::from_row(row))
}

///|
pub async fn commit_workflow_runs(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
  sha : String,
) -> Array[CommitWorkflowRun] {
  let commit_workflow_runs_sql =
    // language = SQL
    #|WITH runs AS (
    #|  SELECT
    #|    number,
    #|    workflow_name,
    #|    status,
    #|    conclusion,
    #|    ROW_NUMBER() OVER (PARTITION BY workflow_path ORDER BY number DESC) AS position
    #|  FROM pipeline_current_run
    #|  WHERE repository_id = $1
    #|    AND ($2 = '' OR source_branch = $3)
    #|    AND commit_sha = $4
    #|    AND merge_check_id IS NULL
    #|)
    #|SELECT number, workflow_name, status, conclusion
    #|FROM runs
    #|WHERE position = 1
    #|ORDER BY number DESC
  client
  .query_all(commit_workflow_runs_sql, params=[
    repository_id.0,
    branch,
    branch,
    sha,
  ])
  .map(row => {
    number: row.get_name("number"),
    workflow_name: row.get_name("workflow_name"),
    state: decode_run_state(row.get_name("status"), row.get_name("conclusion")),
  })
}

///|
pub async fn list_jobs(
  client : @database.Database,
  run_id : RunId,
) -> Array[JobRun] {
  let sql =
    // language = SQL
    #|SELECT
    #|  j.*,
    #|  (
    #|    SELECT original.number
    #|    FROM pipeline_job_reuse reuse
    #|    JOIN pipeline_job source ON source.id = reuse.source_job_id
    #|    JOIN pipeline_current_run original ON original.id = source.run_id
    #|    WHERE reuse.job_id = j.id
    #|  ) AS reused_from,
    #|  a.id AS attempt_id,
    #|  COALESCE(report.revision, 0) AS report_revision
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_attempt a ON a.id = (
    #|  SELECT latest.id
    #|  FROM pipeline_job_attempt latest
    #|  WHERE latest.job_id = j.id
    #|  ORDER BY latest.number DESC
    #|  LIMIT 1
    #|)
    #|LEFT JOIN pipeline_attempt_report report ON report.attempt_id = a.id
    #|WHERE j.run_id = $1
    #|ORDER BY j.ordinal
  client
  .query_all(sql, params=[run_id.0])
  .map(row => {
    let status : String = row.get_name("status")
    {
      id: @ids.Id::new(row.get_name("id")),
      run_id: @ids.Id::new(row.get_name("run_id")),
      job_key: row.get_name("job_key"),
      state: @v1.JobStatus::parse(status) catch {
        _ => raise InvalidRecord
      },
      conclusion: decode_conclusion(row.get_name("conclusion")),
      attempt_id: match (row.get_name("attempt_id") : Int64?) {
        Some(n) => Some(@ids.Id::new(n))
        None => None
      },
      report_revision: row.get_name("report_revision"),
      reused_from: match (row.get_name("reused_from") : Int64?) {
        Some(n) => Some(@ids.Id::new(n))
        None => None
      },
      scheduling_error: row.get_name("scheduling_error"),
      actual_conclusion: decode_conclusion(
        match (row.get_name("actual_conclusion") : String?) {
          Some(value) => Some(value)
          None => row.get_name("conclusion")
        },
      ),
    }
  })
}

///|
pub async fn workflow_run_history(
  c : @database.Database,
  repository_id : @domain.RepositoryId,
  workflow : String,
  page : Int64,
  per_page : Int64,
  status : String,
  branch : String,
) -> (Int64, Array[Run]) {
  let select =
    // language = SQL
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND workflow_path = $2
    #|  AND ($3 = '' OR status = $4 OR conclusion = $5)
    #|  AND ($6 = '' OR source_branch = $7)
  let count_runs_sql =
    // language = SQL
    #|SELECT count(*) n
    $|\{select}
  let list_runs_sql =
    // language = SQL
    #|SELECT *
    $|\{select}
    #|ORDER BY number DESC
    #|LIMIT $8
    #|OFFSET $9
  let count : Int64 = c
    .query_one(count_runs_sql, params=[
      repository_id.0,
      workflow,
      status,
      status,
      status,
      branch,
      branch,
    ])
    .get_name("n")
  let rows = c
    .query_all(list_runs_sql, params=[
      repository_id.0,
      workflow,
      status,
      status,
      status,
      branch,
      branch,
      per_page,
      (page - 1L) * per_page,
    ])
    .map(Run::from_row)
  (count, rows)
}

///|
pub async fn run_attempts(
  c : @database.Database,
  repository_id : @domain.RepositoryId,
  public_id : @ids.PublicRunId,
) -> Array[Run] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_current_run
    #|WHERE repository_id = $1
    #|  AND COALESCE(public_run_id, id) = $2
    #|ORDER BY run_attempt DESC
    #|LIMIT 100
  c
  .query_all(sql, params=[repository_id.0, public_id.0])
  .map(row => Run::from_row(row))
}
