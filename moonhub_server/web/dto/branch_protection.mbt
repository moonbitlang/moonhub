///|
pub fn branch_rule_response(
  rule : @collaboration.BranchRule,
) -> @v1.BranchProtection raise {
  {
    branch: rule.branch,
    required_approvals: @v1.Count::new(rule.required_approvals),
    allow_self_approval: rule.allow_self_approval,
    dismiss_stale_approvals: rule.dismiss_stale_approvals,
    require_last_push_approval: rule.require_last_push_approval,
    preserve_approvals_on_equivalent_rebase: Some(
      rule.preserve_approvals_on_equivalent_rebase,
    ),
    check_policy: rule.check_policy,
    required_checks: rule.checks,
    merge_queue: Nullable(rule.merge_queue),
  }
}
