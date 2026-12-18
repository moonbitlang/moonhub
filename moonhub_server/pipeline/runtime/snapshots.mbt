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
  event : Map[String, Json]
}

///|
pub enum RefEventTag {}

///|
pub type RefEventId = @ids.Id[RefEventTag]

///|
pub enum WorkflowEventTag {}

///|
pub type WorkflowEventId = @ids.Id[WorkflowEventTag]

///|
pub enum MergeCheckTag {}

///|
pub type MergeCheckId = @ids.Id[MergeCheckTag]

///|
pub enum MergeGroupTag {}

///|
pub type MergeGroupId = @ids.Id[MergeGroupTag]

///|
pub(all) enum ReleaseAction {
  Published
  Released
}

///|
pub(all) struct PushRefs {
  reference : String
  before : String
  after : String
}

///|
#derive(ToJson(fields(reference(rename="ref"))))
pub(all) struct MergeGroupEvent {
  action : String
  reference : String
  merge_group : GroupRefs
  repository : @database.WebhookRepository
  sender : GroupSender
  schema_version : Int32?
  event : String?
  occurred_at : String?
}

///|
#derive(ToJson)
pub(all) struct GroupRefs {
  head_sha : String
  head_ref : String
  base_sha : String
  base_ref : String
}

///|
#derive(ToJson)
pub(all) struct GroupSender {
  login : String
  username : String
  id : String
}

///|
#derive(ToJson(fields(reference(rename="ref"))), FromJson(fields(reference(rename="ref"))))
pub(all) struct DispatchEvent {
  action : String
  client_payload : Map[String, Json]
  repository : @database.EventRepository
  reference : String
}

///|
pub(all) enum RunTrigger {
  Manual(Map[String, Json])
  Schedule
  Push(RefEventId, PushRefs)
  Release(RefEventId, @repository.PublishedRelease, ReleaseAction)
  RepositoryDispatch(WorkflowEventId, DispatchEvent)
  WorkflowCompleted(WorkflowEventId, @database.CompletedEvent)
  PullRequest(WorkflowEventId, @database.PullEvent)
  MergeCheck(MergeCheckId, head~ : String, base~ : String)
  MergeGroup(MergeGroupId, MergeGroupEvent)
}

///|
/// Both expression resolution and persisted context come from this trigger.
pub fn RunTrigger::context(
  self : RunTrigger,
  repository : String,
  sha : String,
) -> @workflow.RunContext {
  let event_name = match self {
    Manual(_) => "workflow_dispatch"
    Schedule => "schedule"
    Push(_, _) => "push"
    Release(_, _, _) => "release"
    RepositoryDispatch(_, _) => "repository_dispatch"
    WorkflowCompleted(_, _) => "workflow_run"
    PullRequest(_, _) | MergeCheck(_, ..) => "pull_request"
    MergeGroup(_, _) => "merge_group"
  }
  let (head_ref, base_ref) = match self {
    PullRequest(_, event) =>
      (event.pull_request.head.reference, event.pull_request.base.reference)
    MergeCheck(_, head~, base~) => (head, base)
    _ => ("", "")
  }
  fn fields(value : Json) -> Map[String, Json] {
    guard value is Object(fields) else {
      abort("expected workflow event object")
    }
    fields
  }
  {
    repository,
    sha,
    event_name,
    head_ref,
    base_ref,
    variables: Map([]),
    inputs: if self is Manual(inputs) {
      inputs
    } else {
      Map([])
    },
    release_tag: if self is Release(_, release, _) {
      Some(release.tag_name)
    } else {
      None
    },
    event: match self {
      Push(_, refs) =>
        Some(push_event(repository, refs.reference, refs.before, refs.after))
      Release(_, release, action) =>
        Some(
          release_event(
            repository,
            "refs/tags/" + release.tag_name,
            release,
            published=action is Published,
          ),
        )
      RepositoryDispatch(_, event) => Some(fields(ToJson::to_json(event)))
      WorkflowCompleted(_, event) => Some(fields(ToJson::to_json(event)))
      PullRequest(_, event) => Some(fields(ToJson::to_json(event)))
      MergeGroup(_, event) => Some(fields(ToJson::to_json(event)))
      Manual(_) | Schedule | MergeCheck(_, ..) => None
    },
  }
}

///|
pub(all) enum RerunSelection {
  AllJobs
  FailedJobs
  AllJobsOnSavedRunner
}

///|
pub struct RerunRequest {
  actor_id : @domain.UserId
  pin : String
  previous : Run
  selection : RerunSelection
}

///|
pub fn RerunRequest::new(
  actor_id : @domain.UserId,
  pin : String,
  previous : Run,
  selection : RerunSelection,
) -> RerunRequest raise {
  guard !previous.context
    .map(context => context.event_name == "merge_group")
    .unwrap_or(false) else {
    raise @domain.BadRequest(
      message="Requeue the pull request to check a new merge group.",
    )
  }
  guard previous.state is Completed else {
    raise @domain.BadRequest(
      message="This run is still in progress. Wait for it to finish, then retry.",
    )
  }
  guard !(selection is AllJobsOnSavedRunner) ||
    previous.merge_check_id is Some(_) else {
    raise @domain.BadRequest(
      message="Using a saved runner image requires a full merge request check rerun.",
    )
  }
  { actor_id, pin, previous, selection, }
}

///|
pub(all) enum RunSnapshotRequest {
  Initial(RunTrigger, SnapshotData)
  Rerun(RerunRequest)
}

///|
pub fn RunSnapshotRequest::source_run(self : RunSnapshotRequest) -> RunId? {
  match self {
    Rerun(rerun) => Some(rerun.previous.id)
    Initial(_, _) => None
  }
}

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
pub async fn insert_run_snapshot(
  tx : @database.DbTransaction,
  request : RunSnapshotRequest,
  now? : Int64,
) -> Run {
  let (data, context) = match request {
    Initial(trigger, data) => {
      let saved = trigger.context(data.repository, data.sha)
      let saved = {
        ..saved,
        variables: snapshot_variables(tx, data.repository_id),
      }
      (data, capture_run_event(tx, saved, data.branch, trigger))
    }
    Rerun({ actor_id, pin, previous, .. }) => {
      guard previous.context is Some(saved) else { raise InvalidRecord }
      (
        SnapshotData::{
          repository_id: previous.repository_id,
          repository: saved.repository,
          actor_id,
          pin,
          workflow_path: previous.workflow_path,
          workflow_name: previous.workflow_name,
          branch: previous.source_branch,
          sha: previous.commit_sha,
          source: previous.workflow_source,
          definition: previous.definition,
        },
        saved,
      )
    }
  }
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
  let now = now.unwrap_or_else(() => @env.now().reinterpret_as_int64())
  let event_id = match request {
    Initial(Push(id, _) | Release(id, _, _), _) => Some(id)
    _ => None
  }
  let workflow_event_id = match request {
    Initial(
      RepositoryDispatch(id, _)
      | WorkflowCompleted(id, _)
      | PullRequest(id, _),
      _,
    ) => Some(id)
    _ => None
  }
  let merge_group_id = if request is Initial(MergeGroup(id, _), _) {
    Some(id)
  } else {
    None
  }
  let merge_check_id = match request {
    Initial(MergeCheck(id, ..), _) => Some(id)
    Rerun(rerun) =>
      rerun.previous.merge_check_id.map(id => MergeCheckId::new(id))
    _ => None
  }
  let (public_id, run_attempt, workflow_run_number) = if request.source_run()
    is Some(rerun_source) {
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
    (Some(public_id), attempt, (prior.get_name("workflow_run_number") : Int64?))
  } else {
    let workflow_run_number : Int64 = tx
      .query_one(
        "INSERT INTO pipeline_workflow_run_sequence(repository_id,workflow_path,last_number) VALUES(?,?,1) ON CONFLICT(repository_id,workflow_path) DO UPDATE SET last_number=pipeline_workflow_run_sequence.last_number+1 RETURNING last_number",
        params=[repository_id, workflow_path],
      )
      .get_name("last_number")
    (None, 1L, Some(workflow_run_number))
  }
  validate_secret_policy(
    tx,
    repository_id,
    branch,
    workflow_path,
    Some(context),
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
    let event_ref = run_event_ref(Some(context), branch)
    let github : TitleGithub = {
      repository: context.repository,
      sha,
      event_name: context.event_name,
      reference: event_ref,
      actor: tx
      .query_one("SELECT name_key FROM \"user\" WHERE id=?", params=[actor_id])
      .get_name("name_key"),
      workflow: workflow_name,
      run_number: workflow_run_number.map(n => n.to_string()),
      event: run_event_context(context, event_ref~),
    }
    guard ToJson::to_json(TitleContext::{ github, inputs: context.inputs, })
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
    "INSERT INTO pipeline_run (repository_id, number, requested_by_user_id, workflow_path, workflow_name, display_title, source_branch, commit_sha, source_ref, definition_version, workflow_source, definition_json, trigger_event_id, merge_check_id, context_json, public_run_id, run_attempt, workflow_event_id, workflow_run_number, merge_group_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) RETURNING *",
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
      ToJson::to_json(context).stringify(),
      public_id,
      run_attempt,
      workflow_event_id,
      workflow_run_number,
      merge_group_id,
    ],
  )
  let run = Run::from_row(row)
  if request is Rerun({ selection: AllJobsOnSavedRunner, previous, .. }) {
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
        params=[run.id, previous.id],
      ),
    )
  }
  snapshot_deployments(tx, repository_id, run.id, request.source_run())
  if merge_check_id is Some(merge_check_id) {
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
  if request is Rerun({ selection: FailedJobs, previous, .. }) {
    ignore(
      tx.execute(
        "INSERT INTO pipeline_run_reuse_source(run_id,source_run_id) VALUES(?,?)",
        params=[run.id, previous.id],
      ),
    )
    reuse_successful_jobs(tx, run.id, previous.id)
  }
  schedule_run(tx, run, now)
  advance_run_and_successors(tx, run.id, now)
  Run::from_row(
    tx.query_one("SELECT * FROM pipeline_current_run WHERE id=?", params=[
      run.id,
    ]),
  )
}
