///|
pub fn job_response(job : @runtime.JobRun) -> @v1.JobResponse {
  {
    key: job.job_key,
    status: job.state,
    conclusion: Nullable(job.conclusion),
    actual_conclusion: Nullable(job.actual_conclusion),
    reused_from: Nullable(job.reused_from),
    attempt_id: Nullable(job.attempt_id),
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
) -> @v1.Variable {
  {
    name: variable.name,
    value: variable.value,
    version: variable.version,
    created_at: timestamp(variable.created_at),
    updated_at: timestamp(variable.updated_at),
  }
}

///|
pub fn compact_run(run : @runtime.Run) -> @v1.CompactRun raise {
  run_summary(run.summary())
}

///|
pub fn run_summary(run : @runtime.RunSummary) -> @v1.CompactRun raise {
  {
    state: run.state,
    identity: {
      number: run.number,
      run_id: run.public_id,
      run_attempt: run.run_attempt,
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
    context: Nullable(run.context),
  }
}

///|
pub fn job_detail(
  job : @runtime.JobRun,
  environment : @environment.Definition?,
) -> @v1.JobDetail {
  let j = job_response(job)
  @v1.JobDetail::{
    key: j.key,
    status: j.status,
    conclusion: j.conclusion,
    actual_conclusion: j.actual_conclusion,
    attempt_id: j.attempt_id,
    reused_from: j.reused_from,
    environment: Nullable(environment),
    scheduling_error: Nullable(nonempty(job.scheduling_error)),
  }
}
