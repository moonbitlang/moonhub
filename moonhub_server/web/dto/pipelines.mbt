///|
pub fn job_response(job : @runtime.JobRun) -> @v1.JobResponse raise {
  {
    key: job.job_key,
    status: job.state,
    conclusion: Nullable(job.conclusion),
    actual_conclusion: Nullable(job.actual_conclusion),
    reused_from: Nullable(job.reused_from.map(@v1.ResourceNumber::new)),
    attempt_id: optional_id(job.attempt_id),
  }
}

///|
pub fn secret_response(
  secret : @runtime.RepositorySecret,
) -> @v1.SecretMetadata raise {
  {
    name: secret.name,
    branch: secret.branch,
    workflow: secret.workflow_path,
    version: @v1.Version::new(secret.version),
    created_at: timestamp(secret.created_at),
    updated_at: timestamp(secret.updated_at),
  }
}

///|
pub fn variable_response(
  variable : @runtime.RepositoryVariable,
) -> @v1.Variable raise {
  {
    name: variable.name,
    value: variable.value,
    version: @v1.Version::new(variable.version),
    created_at: timestamp(variable.created_at),
    updated_at: timestamp(variable.updated_at),
  }
}

///|
pub fn compact_run(run : @runtime.Run) -> @v1.CompactRun raise {
  run_summary(run.summary())
}

///|
pub fn run_state(run : @runtime.RunSummary) -> @v1.RunState raise {
  match (run.state, run.conclusion) {
    (Queued, None) => Queued
    (Running, None) => Running
    (Completed, Some(Success)) => Completed(Success)
    (Completed, Some(Failure)) => Completed(Failure)
    (Completed, Some(Lost)) => Completed(Lost)
    (Completed, Some(TimedOut)) => Completed(TimedOut)
    (Completed, Some(Cancelled)) => Completed(Cancelled)
    _ => raise Failure::Failure("inconsistent run state")
  }
}

///|
pub fn run_summary(run : @runtime.RunSummary) -> @v1.CompactRun raise {
  {
    state: run_state(run),
    identity: {
      number: @v1.ResourceNumber::new(run.number),
      run_id: @v1.ResourceId::new(run.public_id),
      run_attempt: @v1.Count::new(run.run_attempt),
      workflow: run.workflow_path,
      name: run.workflow_name,
      branch: run.source_branch,
      commit_sha: @v1.CommitId::parse(run.commit_sha),
      created_at: timestamp(run.created_at),
    },
  }
}

///|
pub fn run_response(run : @runtime.Run) -> @v1.RunResponse raise {
  let compact = compact_run(run)
  {
    identity: compact.identity,
    state: compact.state,
    context: Nullable(
      run.context.map(c => @v1.RunContext::{
        repository: c.repository,
        sha: c.sha,
        event_name: c.event_name,
        head_ref: c.head_ref,
        base_ref: c.base_ref,
        inputs: c.inputs,
        variables: c.variables,
        event: c.event,
        release_tag: c.release_tag,
      }),
    ),
  }
}

///|
pub fn deployment(d : @runtime.JobDeployment) -> @v1.JobDeployment raise {
  {
    job_id: @v1.ResourceId::new(d.job_id),
    job_key: d.job_key,
    environment_id: @v1.ResourceId::new(d.environment_id),
    name: d.name,
    url: d.url,
    policy_version: @v1.Version::new(d.policy_version),
    state: d.state,
    can_review: d.can_review,
    reviews: d.reviews.map(r => @v1.DeploymentReview::{
      actor_id: optional_id(r.actor_id),
      decision: r.decision,
      policy_version: @v1.Version::new(r.policy_version),
      created_at: r.created_at,
    }),
  }
}

///|
pub fn log_page(logs : @runtime.LogPage) -> @v1.LogPage raise {
  {
    chunks: logs.chunks.map(c => @v1.LogChunk::{
      id: c.id,
      step: c.step_id,
      stream: c.stream,
      text: c.text,
    }),
    next_cursor: @v1.Cursor::new(@string.parse_int64(logs.next_cursor)),
    has_more: logs.has_more,
    complete: logs.complete,
  }
}

///|
pub fn job_detail(
  job : @runtime.JobRun,
  environment : @environment.Definition?,
) -> @v1.JobDetail raise {
  let j = job_response(job)
  @v1.JobDetail::{
    key: j.key,
    status: j.status,
    conclusion: j.conclusion,
    actual_conclusion: j.actual_conclusion,
    attempt_id: j.attempt_id,
    reused_from: j.reused_from,
    environment: Nullable(
      environment.map(e => @v1.JobEnvironment::{
        name: e.name,
        selector: e.selector,
        architecture: e.architecture,
        image: e.image,
        labels: e.labels,
      }),
    ),
    scheduling_error: Nullable(nonempty(job.scheduling_error)),
  }
}
