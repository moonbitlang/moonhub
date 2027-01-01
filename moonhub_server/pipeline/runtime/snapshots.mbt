///|
#derive(ToJson)
priv struct TitleContext {
  github : TitleGithub
  inputs : Map[String, Json]
  vars : Map[String, String]
}

///|
#derive(ToJson(fields(reference(rename="ref"))))
priv struct TitleGithub {
  repository : String
  sha : String
  event_name : String
  reference : String
  ref_name : String
  head_ref : String
  base_ref : String
  actor : String
  workflow : String
  run_attempt : String
  run_number : String?
  event : Map[String, Json]
}

///|
pub using @queries {type RefEventTag}

///|
pub using @queries {type RefEventId}

///|
pub using @queries {type WorkflowEventTag}

///|
pub using @queries {type WorkflowEventId}

///|
pub using @queries {type MergeCheckTag}

///|
pub using @queries {type MergeCheckId}

///|
pub using @queries {type MergeGroupTag}

///|
pub using @queries {type MergeGroupId}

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
pub using @database {
  type DispatchEvent,
  type MergeGroupEvent,
  type GroupSender,
  type GroupRefs,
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
  guard previous.state is Completed(_) else {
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
pub using @queries {type SnapshotData}

///|
const DEFAULT_MAX_ACTIVE_RUNS_PER_REPO : Int64 = 256L

///|
const DEFAULT_MAX_ACTIVE_RUNS_PER_USER : Int64 = 256L

///|
fn parse_quota_env(name : String, fallback : Int64) -> Int64 {
  match @env.get_env_var(name) {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.is_empty() {
        return fallback
      }
      let parsed = Some(@string.parse_int64(trimmed, radix=10)) catch {
        _ => None
      }
      match parsed {
        Some(v) if v >= 1L && v <= 10000L => v
        _ => fallback
      }
    }
    None => fallback
  }
}

///|
async fn enforce_active_run_quotas(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
) -> Unit {
  let repo_limit = parse_quota_env(
    "MOONHUB_MAX_ACTIVE_RUNS_PER_REPO",
    DEFAULT_MAX_ACTIVE_RUNS_PER_REPO,
  )
  let user_limit = parse_quota_env(
    "MOONHUB_MAX_ACTIVE_RUNS_PER_USER",
    DEFAULT_MAX_ACTIVE_RUNS_PER_USER,
  )
  let (repo_active, user_active) = @queries.active_run_counts(
    tx, repository_id, actor_id,
  )
  guard repo_active < repo_limit else {
    raise @domain.Forbidden(
      message="Active CI run quota exceeded for this repository (limit: \{repo_limit}). Wait for active runs to finish or cancel them.",
    )
  }
  guard user_active < user_limit else {
    raise @domain.Forbidden(
      message="Active CI run quota exceeded for this user (limit: \{user_limit}). Wait for active runs to finish or cancel them.",
    )
  }
}

///|
pub async fn insert_run_snapshot(
  tx : @database.DbTransaction,
  request : RunSnapshotRequest,
  now? : Int64,
  untrusted_fork~ : Bool = false,
) -> Run {
  let scope = match request {
    Initial(_, data) => data.repository_id
    Rerun({ previous, .. }) => previous.repository_id
  }
  guard @queries.lock_schedule_scope(tx, scope.0, wait=true) else {
    raise @domain.NotFound(message="repository is no longer available")
  }
  tx.lock(PipelineConfig(scope.0), shared=true)
  let (data, context) = match request {
    Initial(trigger, data) => {
      let saved = trigger.context(data.repository, data.sha)
      let saved = {
        ..saved,
        variables: @queries.snapshot_variables(tx, data.repository_id),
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
    definition,
    ..
  } = data
  enforce_active_run_quotas(tx, repository_id, actor_id)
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
  let (public_id, run_attempt, workflow_run_number) = @queries.run_sequence(
    tx,
    request.source_run(),
    repository_id,
    sha,
    workflow_path,
  )
  validate_secret_policy(
    tx,
    repository_id,
    branch,
    workflow_path,
    Some(context),
    definition.jobs,
  )
  let number = @queries.next_run_number(tx, repository_id)
  let display_title = if definition.run_name.is_empty() {
    workflow_name
  } else {
    let event_ref = run_event_ref(Some(context), branch)
    let github : TitleGithub = {
      repository: context.repository,
      sha,
      event_name: context.event_name,
      reference: event_ref,
      ref_name: github_ref_name(event_ref),
      head_ref: context.head_ref,
      base_ref: context.base_ref,
      actor: @queries.actor_name(tx, actor_id),
      workflow: workflow_name,
      run_attempt: run_attempt.to_string(),
      run_number: workflow_run_number.map(n => n.to_string()),
      event: run_event_context(context, event_ref~),
    }
    guard ToJson::to_json(TitleContext::{
        github,
        inputs: context.inputs,
        vars: context.variables,
      })
      is Object(fields) else {
      abort("expected title context")
    }
    let title = @workflow.scheduling_template(
      definition.run_name,
      fields,
      extended=true,
    ) catch {
      @workflow.InvalidWorkflow(message) => raise @domain.BadRequest(message~)
    }
    guard !title.is_empty() &&
      @utf8.encode(title).length() <= 512 &&
      !title.contains("\u0000") else {
      raise @domain.BadRequest(message="run-name requires 1 to 512 UTF-8 bytes")
    }
    title
  }
  let effective_untrusted_fork = match request {
    Rerun({ previous, .. }) =>
      untrusted_fork || @queries.is_untrusted_fork_run(tx, previous.id)
    _ => untrusted_fork
  }
  let run = @queries.insert_run(
    tx,
    data,
    number,
    display_title,
    event_id,
    merge_check_id,
    context,
    public_id,
    run_attempt,
    workflow_event_id,
    workflow_run_number,
    merge_group_id,
    untrusted_fork=effective_untrusted_fork,
  )
  if request is Rerun({ selection: AllJobsOnSavedRunner, previous, .. }) {
    @queries.copy_saved_environments(tx, run.id, previous.id)
  }
  snapshot_deployments(tx, repository_id, run.id, request.source_run())
  if merge_check_id is Some(id) {
    guard @check_db.queue_merge_check(tx, number, actor_id, id) == 1 else {
      raise @domain.StaleVersion(
        message="Merge check candidate changed before publication.",
      )
    }
  }
  ignore(@queries.insert_jobs(tx, run.id, definition.jobs))
  if request is Rerun({ selection: FailedJobs, previous, .. }) {
    @queries.save_reuse_source(tx, run.id, previous.id)
    reuse_successful_jobs(tx, run.id, previous.id)
  }
  schedule_run(tx, run, now)
  advance_run_and_successors(tx, run.id, now)
  @queries.current_run(tx, run.id)
}

///|
async fn snapshot_deployments(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  run_id : RunId,
  rerun_source : RunId?,
) -> Unit {
  let snapshot = if rerun_source is Some(source) {
    match @queries.historical_deployment_snapshot(tx, source) {
      Some(previous) => previous
      None => @queries.encode_deployment_snapshot([])
    }
  } else {
    let environments = @queries.deployment_environments(tx, repository_id)
    for environment in environments {
      guard environment.variable_bytes() <= 262144 else {
        raise @domain.BadRequest(
          message="Environment variable snapshot exceeds 256 KiB.",
        )
      }
    }
    @queries.encode_deployment_snapshot(environments)
  }
  guard snapshot.byte_length() <= 1048576 else {
    raise @domain.BadRequest(
      message="Deployment configuration snapshot exceeds 1 MiB.",
    )
  }
  @queries.insert_deployment_snapshot(tx, run_id, snapshot)
}
