///|
pub async fn create_repository(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  addresses : @repository.SshAddressConfig,
  token : String,
  input : @v1.CreateRepositoryRequest,
) -> @v1.RepositoryResponse {
  @repository.create_empty_repository(
    pool,
    root,
    actor,
    { owner: input.owner, name: input.name, },
    input.visibility.unwrap_or(Private).to_string(),
    addresses,
    write_token=token,
  )
}

///|
fn policy(options : @v1.MergeQueueOptions) -> @collaboration.MergeQueuePolicy {
  let defaults = @collaboration.default_merge_queue_policy()
  {
    merge_method: options.merge_method.unwrap_or(defaults.merge_method),
    only_passing: options.only_passing.unwrap_or(defaults.only_passing),
    build_concurrency: options.build_concurrency
    .map(n => n.0)
    .unwrap_or(defaults.build_concurrency),
    timeout_minutes: options.timeout_minutes
    .map(n => n.0)
    .unwrap_or(defaults.timeout_minutes),
    minimum_batch: options.minimum_batch
    .map(n => n.0)
    .unwrap_or(defaults.minimum_batch),
    maximum_batch: options.maximum_batch
    .map(n => n.0)
    .unwrap_or(defaults.maximum_batch),
    batch_wait_minutes: options.batch_wait_minutes
    .map(n => n.0)
    .unwrap_or(defaults.batch_wait_minutes),
  }
}

///|
pub async fn protect_branch(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  branch : String,
  token : String,
  input : @v1.SetBranchProtection?,
) -> @v1.ProtectionResult {
  let queue = input.bind(rule => rule.merge_queue)
  @collaboration.change_branch_rule(
    pool,
    root,
    actor,
    scope,
    branch,
    input is Some(_),
    input.map(rule => rule.required_approvals.0).unwrap_or(0L),
    allow_self_approval=input is Some({ allow_self_approval: true, .. }),
    checks=input
      .map(rule => rule.required_checks.map(@v1.RequiredCheck::selector))
      .unwrap_or([]),
    merge_queue=queue.bind(q => q.0).map(policy),
    preserve_merge_queue=queue is None,
    write_token=token,
  )
  { branch, enabled: input is Some(_), }
}
