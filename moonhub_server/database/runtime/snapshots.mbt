///|
pub enum RefEventTag {}

///|
pub type RefEventId = @ids.Id[RefEventTag]

///|
pub enum WorkflowEventTag {}

///|
pub type WorkflowEventId = @ids.Id[WorkflowEventTag]

///|
pub using @ids {type MergeCheckTag, type MergeCheckId}

///|
pub enum MergeGroupTag {}

///|
pub type MergeGroupId = @ids.Id[MergeGroupTag]

///|
pub(all) struct SnapshotData {
  repository_id : @domain.RepositoryId
  actor_id : @domain.UserId
  workflow_path : String
  workflow_name : String
  branch : String
  sha : String
  pin : String
  source : String
  definition : @workflow.Workflow
  repository : String
}

///|
pub async fn run_sequence(
  tx : @database.DbTransaction,
  source_run : RunId?,
  repository_id : @domain.RepositoryId,
  sha : String,
  workflow_path : String,
) -> (@ids.PublicRunId?, @ids.RunAttempt, Int64?) {
  let (public_id, run_attempt, workflow_run_number) = if source_run
    is Some(rerun_source) {
    let prior = tx.query_one(
      "SELECT COALESCE(public_run_id,id) AS public_id,workflow_run_number FROM pipeline_current_run WHERE id=$1 AND repository_id=$2 AND commit_sha=$3 AND status='completed'",
      params=[rerun_source.0, repository_id.0, sha],
    )
    let public_id : @ids.PublicRunId = @ids.Id::new(prior.get_name("public_id"))
    let attempt : @ids.RunAttempt = @ids.Id::new(
      tx
      .query_one(
        "SELECT MAX(run_attempt)+1 AS attempt FROM pipeline_run WHERE COALESCE(public_run_id,id)=$1",
        params=[public_id.0],
      )
      .get_name("attempt"),
    )
    (Some(public_id), attempt, (prior.get_name("workflow_run_number") : Int64?))
  } else {
    let workflow_run_number : Int64 = tx
      .query_one(
        "INSERT INTO pipeline_workflow_run_sequence(repository_id,workflow_path,last_number) VALUES($1,$2,1) ON CONFLICT(repository_id,workflow_path) DO UPDATE SET last_number=pipeline_workflow_run_sequence.last_number+1 RETURNING last_number",
        params=[repository_id.0, workflow_path],
      )
      .get_name("last_number")
    (None, @ids.RunAttempt::new(1L), Some(workflow_run_number))
  }
  (public_id, run_attempt, workflow_run_number)
}

///|
pub async fn next_run_number(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> RunNumber {
  let number : RunNumber = @ids.Id::new(
    tx
    .query_one(
      "SELECT COALESCE(MAX(number), 0) + 1 AS number FROM pipeline_run WHERE repository_id = $1",
      params=[repository_id.0],
    )
    .get_name("number"),
  )
  number
}

///|
pub async fn actor_name(
  tx : @database.DbTransaction,
  actor_id : @domain.UserId,
) -> String {
  tx
  .query_one("SELECT name_key FROM \"user\" WHERE id=$1", params=[actor_id.0])
  .get_name("name_key")
}

///|
pub async fn insert_run(
  tx : @database.DbTransaction,
  data : SnapshotData,
  number : RunNumber,
  display_title : String,
  event_id : RefEventId?,
  merge_check_id : MergeCheckId?,
  context : @workflow.RunContext,
  public_id : @ids.PublicRunId?,
  run_attempt : @ids.RunAttempt,
  workflow_event_id : WorkflowEventId?,
  workflow_run_number : Int64?,
  merge_group_id : MergeGroupId?,
) -> Run {
  let {
    repository_id,
    actor_id,
    workflow_path,
    workflow_name,
    branch,
    sha,
    pin,
    source,
    definition,
    ..
  } = data
  let row = tx.query_one(
    "INSERT INTO pipeline_run (repository_id, number, requested_by_user_id, workflow_path, workflow_name, display_title, source_branch, commit_sha, source_ref, definition_version, workflow_source, definition_json, trigger_event_id, merge_check_id, context_json, public_run_id, run_attempt, workflow_event_id, workflow_run_number, merge_group_id) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, $20) RETURNING *",
    params=[
      repository_id.0,
      number.0,
      actor_id.0,
      workflow_path,
      workflow_name,
      display_title,
      branch,
      sha,
      pin,
      @workflow.format_version.to_int64(),
      source,
      ToJson::to_json(definition).stringify(),
      event_id.map(id => id.0),
      merge_check_id.map(id => id.0),
      ToJson::to_json(context).stringify(),
      public_id.map(id => id.0),
      run_attempt.0,
      workflow_event_id.map(id => id.0),
      workflow_run_number,
      merge_group_id.map(id => id.0),
    ],
  )
  Run::from_row(row)
}

///|
pub async fn copy_saved_environments(
  tx : @database.DbTransaction,
  run_id : RunId,
  previous_id : RunId,
) -> Unit {
  ignore(
    tx.execute(
      (
        #|INSERT INTO pipeline_run_saved_environment(run_id,job_key,environment_json,expanded_identity_json)
        #|SELECT $1,j.job_key,saved.environment_json,expanded.identity_json
        #|FROM pipeline_job j
        #|JOIN pipeline_job_saved_runner_image saved ON saved.job_id=j.id
        #|LEFT JOIN pipeline_expanded_job_runner_identity expanded ON expanded.job_id=j.id
        #|WHERE j.run_id=$2
      ),
      params=[run_id.0, previous_id.0],
    ),
  )
}

///|
pub async fn insert_jobs(
  tx : @database.DbTransaction,
  run_id : RunId,
  definition : @workflow.Workflow,
) -> Unit {
  for ordinal, job in definition.jobs {
    let _ = tx.execute(
      "INSERT INTO pipeline_job (run_id, job_key, ordinal, status, matrix_group, max_parallel, matrix_fail_fast, requires_containers) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
      params=[
        run_id.0,
        job.id,
        ordinal.to_int64(),
        "waiting",
        job.matrix_group,
        job.max_parallel.to_int64(),
        job.fail_fast,
        job.containers is Some(_),
      ],
    )
  }
  for job in definition.jobs {
    let job_id : JobId = @ids.Id::new(
      tx
      .query_one(
        "SELECT id FROM pipeline_job WHERE run_id = $1 AND job_key = $2",
        params=[run_id.0, job.id],
      )
      .get_name("id"),
    )
    for label in job.runs_on {
      let _ = tx.execute(
        "INSERT INTO pipeline_job_label (job_id, label) VALUES ($1, $2)",
        params=[job_id.0, label],
      )
    }
    if !job.runner_group.is_empty() {
      ignore(
        tx.execute(
          "INSERT INTO pipeline_job_runner_group(job_id,group_name) VALUES($1,$2)",
          params=[job_id.0, job.runner_group],
        ),
      )
    }
    for need in job.needs {
      let _ = tx.execute(
        "INSERT INTO pipeline_job_need (run_id, job_key, needs_job_key) VALUES ($1, $2, $3)",
        params=[run_id.0, job.id, need],
      )
    }
  }
}

///|
pub async fn save_reuse_source(
  tx : @database.DbTransaction,
  run_id : RunId,
  previous_id : RunId,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO pipeline_run_reuse_source(run_id,source_run_id) VALUES($1,$2)",
      params=[run_id.0, previous_id.0],
    ),
  )
}

///|
pub async fn current_run(tx : @database.DbTransaction, run_id : RunId) -> Run {
  Run::from_row(
    tx.query_one("SELECT * FROM pipeline_current_run WHERE id=$1", params=[
      run_id.0,
    ]),
  )
}
