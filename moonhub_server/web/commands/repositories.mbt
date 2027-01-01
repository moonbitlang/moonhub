///|
pub async fn create_repository(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  addresses : @repository.SshAddressConfig,
  token : String,
  input : @v1.CreateRepositoryRequest,
  https_origin? : String,
) -> @v1.RepositoryResponse {
  @repository.create_empty_repository(
    pool,
    root,
    actor,
    { owner: input.owner, name: input.name, },
    input.visibility.unwrap_or(Private).to_string(),
    addresses,
    write_token=token,
    https_origin?,
  )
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
  @collaboration.change_branch_rule(
    pool,
    root,
    actor,
    scope,
    branch,
    match input {
      None => Remove
      Some(rule) =>
        Protect({
          approvals: rule.required_approvals.0,
          allow_self_approval: rule.allow_self_approval,
          checks: rule.required_checks,
          merge_queue: @v1.patch(
            rule.merge_queue,
            @v1.MergeQueueOptions::policy,
          ),
        })
    },
    write_token=token,
    dismiss_stale_approvals?=input.bind(rule => rule.dismiss_stale_approvals),
    require_last_push_approval?=input.bind(rule => {
      rule.require_last_push_approval
    }),
    preserve_approvals_on_equivalent_rebase?=input.bind(rule => {
      rule.preserve_approvals_on_equivalent_rebase
    }),
    check_policy?=input.bind(rule => rule.check_policy),
  )
  { branch, enabled: input is Some(_), }
}
