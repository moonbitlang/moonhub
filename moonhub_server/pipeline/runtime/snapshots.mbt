///|
#derive(ToJson)
priv struct TitleContext {
  github : TitleGithub
  inputs : Map[String, Json]
}

///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct TitleGithub {
  repository : String
  sha : String
  event_name : String
  reference : String
  actor : String
  workflow : String
  run_number : String?
  event : Map[String, Json]?
}

///|
pub(all) enum RunTrigger {
  Manual
  Schedule
  Push(Int64)
  Release(Int64)
  WorkflowEvent(Int64)
  MergeCheck(Int64)
  MergeGroup(Int64)
}

///|
pub(all) enum JobSelection {
  AllJobs
  FailedJobs
}

///|
pub(all) enum RunnerSelection {
  CurrentRunner
  SavedRunner
}

///|
pub(all) struct RerunRequest {
  source_run : RunId
  check : Int64?
  jobs : JobSelection
  runner : RunnerSelection
}

///|
pub(all) enum RunOrigin {
  Initial(RunTrigger)
  Rerun(RerunRequest)
}

///|
pub(all) struct RunSnapshotRequest {
  repository_id : @domain.RepositoryId
  actor_id : @domain.UserId
  workflow_path : String
  workflow_name : String
  branch : String
  sha : String
  pin : String
  source : String
  definition : @workflow.Workflow
  context : @workflow.RunContext?
  origin : RunOrigin
}

///|
pub async fn insert_run_snapshot(
  tx : @database.DbTransaction,
  request : RunSnapshotRequest,
  now? : Int64,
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
    context,
    origin,
  } = request
  let now = now.unwrap_or_else(() => @env.now().reinterpret_as_int64())
  let event_id = match origin {
    Initial(Push(id)) | Initial(Release(id)) => id
    _ => 0L
  }
  let workflow_event_id = if origin is Initial(WorkflowEvent(id)) {
    id
  } else {
    0L
  }
  let merge_group_id = if origin is Initial(MergeGroup(id)) { id } else { 0L }
  let merge_check_id = match origin {
    Initial(MergeCheck(id)) => id
    Rerun(rerun) => rerun.check.unwrap_or(0L)
    _ => 0L
  }
  let rerun_source = if origin is Rerun(rerun) {
    rerun.source_run.0
  } else {
    0L
  }
  let context = if origin is Initial(_) && context is Some(saved) {
    let saved = { ..saved, variables: snapshot_variables(tx, repository_id), }
    Some(capture_run_event(tx, saved, branch, event_id, merge_check_id))
  } else {
    context
  }
  let (public_id, run_attempt, workflow_run_number) = if origin is Initial(_) {
    let workflow_run_number : Int64 = tx
      .query_one(
        "INSERT INTO pipeline_workflow_run_sequence(repository_id,workflow_path,last_number) VALUES(?,?,1) ON CONFLICT(repository_id,workflow_path) DO UPDATE SET last_number=pipeline_workflow_run_sequence.last_number+1 RETURNING last_number",
        params=[repository_id, workflow_path],
      )
      .get_name("last_number")
    (0L, 1L, Some(workflow_run_number))
  } else {
    let prior = tx.query_one(
      "SELECT COALESCE(public_run_id,id) AS public_id,workflow_run_number FROM pipeline_current_run WHERE id=? AND repository_id=? AND commit_sha=? AND status='completed'",
      params=[rerun_source, repository_id, sha],
    )
    let public_id : Int64 = prior.get_name("public_id")
    let attempt : Int64 = tx
      .query_one(
        "SELECT MAX(run_attempt)+1 AS attempt FROM pipeline_run WHERE COALESCE(public_run_id,id)=?",
        params=[public_id],
      )
      .get_name("attempt")
    (public_id, attempt, (prior.get_name("workflow_run_number") : Int64?))
  }
  validate_secret_policy(
    tx,
    repository_id,
    branch,
    workflow_path,
    context,
    definition.jobs,
  )
  let number : Int64 = tx
    .query_one(
      "SELECT COALESCE(MAX(number), 0) + 1 AS number FROM pipeline_run WHERE repository_id = ?",
      params=[repository_id],
    )
    .get_name("number")
  let display_title = if definition.run_name.is_empty() {
    workflow_name
  } else {
    let event_ref = run_event_ref(context, branch)
    let github : TitleGithub = {
      repository: context.map(c => c.repository).unwrap_or(""),
      sha,
      event_name: context.map(c => c.event_name).unwrap_or("workflow_dispatch"),
      reference: event_ref,
      actor: tx
      .query_one("SELECT name_key FROM \"user\" WHERE id=?", params=[actor_id])
      .get_name("name_key"),
      workflow: workflow_name,
      run_number: workflow_run_number.map(n => n.to_string()),
      event: context.map(c => run_event_context(c, event_ref~)),
    }
    guard ToJson::to_json(TitleContext::{
        github,
        inputs: context.map(c => c.inputs).unwrap_or(Map([])),
      })
      is Object(fields) else {
      abort("expected title context")
    }
    let title = @workflow.scheduling_template(definition.run_name, fields) catch {
      @workflow.InvalidWorkflow(message) => raise @domain.BadRequest(message~)
    }
    guard !title.is_empty() &&
      @utf8.encode(title).length() <= 512 &&
      !title.contains("\u0000") else {
      raise @domain.BadRequest(message="run-name requires 1 to 512 UTF-8 bytes")
    }
    title
  }
  let row = tx.query_one(
    "INSERT INTO pipeline_run (repository_id, number, requested_by_user_id, workflow_path, workflow_name, display_title, source_branch, commit_sha, source_ref, definition_version, workflow_source, definition_json, trigger_event_id, merge_check_id, context_json, public_run_id, run_attempt, workflow_event_id, workflow_run_number, merge_group_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULLIF(CAST(? AS BIGINT), 0), NULLIF(CAST(? AS BIGINT), 0), NULLIF(?, ''), NULLIF(CAST(? AS BIGINT), 0), ?, NULLIF(CAST(? AS BIGINT), 0), NULLIF(CAST(? AS BIGINT), 0), NULLIF(CAST(? AS BIGINT), 0)) RETURNING *",
    params=[
      repository_id,
      number,
      actor_id,
      workflow_path,
      workflow_name,
      display_title,
      branch,
      sha,
      pin,
      @workflow.format_version.to_int64(),
      source,
      ToJson::to_json(definition).stringify(),
      event_id,
      merge_check_id,
      context.map(value => ToJson::to_json(value).stringify()).unwrap_or(""),
      public_id,
      run_attempt,
      workflow_event_id,
      workflow_run_number.unwrap_or(0L),
      merge_group_id,
    ],
  )
  let run = Run::from_row(row)
  if origin is Rerun({ runner: SavedRunner, .. }) {
    ignore(
      tx.execute(
        (
          #|INSERT INTO pipeline_run_saved_environment(run_id,job_key,environment_json,expanded_identity_json)
          #|SELECT ?,j.job_key,saved.environment_json,expanded.identity_json
          #|FROM pipeline_job j
          #|JOIN pipeline_job_saved_runner_image saved ON saved.job_id=j.id
          #|LEFT JOIN pipeline_expanded_job_runner_identity expanded ON expanded.job_id=j.id
          #|WHERE j.run_id=?
        ),
        params=[run.id, rerun_source],
      ),
    )
  }
  snapshot_deployments(tx, repository_id, run.id, rerun_source)
  if merge_check_id != 0L {
    ignore(
      tx.execute(
        "UPDATE merge_check SET run_number = ?, requested_by_user_id = ?, state = 'queued', conclusion = '', last_error = '' WHERE id = ?",
        params=[number, actor_id, merge_check_id],
      ),
    )
  }
  for ordinal, job in definition.jobs {
    let _ = tx.execute(
      "INSERT INTO pipeline_job (run_id, job_key, ordinal, status, matrix_group, max_parallel, matrix_fail_fast, requires_containers) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
      params=[
        run.id,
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
    let job_id : JobId = tx
      .query_one(
        "SELECT id FROM pipeline_job WHERE run_id = ? AND job_key = ?",
        params=[run.id, job.id],
      )
      .get_name("id")
    for label in job.runs_on {
      let _ = tx.execute(
        "INSERT INTO pipeline_job_label (job_id, label) VALUES (?, ?)",
        params=[job_id, label],
      )
    }
    if !job.runner_group.is_empty() {
      ignore(
        tx.execute(
          "INSERT INTO pipeline_job_runner_group(job_id,group_name) VALUES(?,?)",
          params=[job_id, job.runner_group],
        ),
      )
    }
    for need in job.needs {
      let _ = tx.execute(
        "INSERT INTO pipeline_job_need (run_id, job_key, needs_job_key) VALUES (?, ?, ?)",
        params=[run.id, job.id, need],
      )
    }
  }
  if origin is Rerun({ jobs: FailedJobs, .. }) {
    ignore(
      tx.execute(
        "INSERT INTO pipeline_run_reuse_source(run_id,source_run_id) VALUES(?,?)",
        params=[run.id, rerun_source],
      ),
    )
    reuse_successful_jobs(tx, run.id, rerun_source)
  }
  schedule_run(tx, run, now)
  advance_run_and_successors(tx, run.id, now)
  Run::from_row(
    tx.query_one("SELECT * FROM pipeline_current_run WHERE id=?", params=[
      run.id,
    ]),
  )
}
