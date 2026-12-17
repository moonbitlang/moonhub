///|
pub fn branch_rule_response(
  rule : @collaboration.BranchRule,
) -> @v1.BranchProtection raise {
  {
    branch: rule.branch,
    required_approvals: @v1.Count::new(rule.required_approvals),
    allow_self_approval: rule.allow_self_approval,
    required_checks: rule.checks.map(selector => {
      let parts = selector.split("::").map(x => x.to_owned()).collect()
      match parts {
        [workflow, "job", name] => @v1.RequiredCheck::Job(workflow, name)
        [workflow, "check", name] => @v1.RequiredCheck::Check(workflow, name)
        _ => @v1.RequiredCheck::Workflow(selector)
      }
    }),
    merge_queue: Nullable(
      rule.merge_queue.map(queue => @v1.MergeQueuePolicy::{
        merge_method: queue.merge_method,
        only_passing: queue.only_passing,
        build_concurrency: @v1.Count::new(queue.build_concurrency),
        timeout_minutes: @v1.Count::new(queue.timeout_minutes),
        minimum_batch: @v1.Count::new(queue.minimum_batch),
        maximum_batch: @v1.Count::new(queue.maximum_batch),
        batch_wait_minutes: @v1.Count::new(queue.batch_wait_minutes),
      }),
    ),
  }
}

///|
pub fn merge_queue_response(
  branch : String,
  items : Array[@collaboration.MergeQueueItem],
) -> @v1.MergeQueue raise {
  {
    branch,
    items: items.map(item => @v1.QueueItem::{
      id: @v1.ResourceId::new(item.id),
      number: @v1.ResourceNumber::new(item.number),
      title: item.title,
      state: item.state,
      candidate_sha: item.candidate_sha,
      run_numbers: item.run_numbers.map(@v1.ResourceNumber::new),
    }),
  }
}
