///|
pub struct Rule {
  branch : String
  required_approvals : Int64
  allow_self_approval : Bool
  merge_queue : @v1.MergeQueuePolicy?
  dismiss_stale_approvals : Bool
  require_last_push_approval : Bool
  preserve_approvals_on_equivalent_rebase : Bool
  check_policy : String
}

///|
fn queue_policy(row : @pgclient.Row) -> @v1.MergeQueuePolicy raise {
  let mode : String = row.get_name("queue_mode")
  let policy : @v1.MergeQueuePolicy = {
    build_concurrency: @v1.Count::new(row.get_name("queue_build_concurrency")),
    timeout_minutes: @v1.Count::new(row.get_name("queue_timeout_minutes")),
    minimum_batch: @v1.Count::new(row.get_name("queue_minimum_batch")),
    maximum_batch: @v1.Count::new(row.get_name("queue_maximum_batch")),
    batch_wait_minutes: @v1.Count::new(row.get_name("queue_batch_wait_minutes")),
    merge_method: row.get_name("queue_merge_method"),
    only_passing: row.get_name("queue_only_passing"),
    queue_mode: if mode == "speculative" {
      None
    } else {
      Some(mode)
    },
  }
  guard policy.valid() else {
    raise Failure::Failure("invalid stored queue policy")
  }
  policy
}

///|
fn decode_rule(row : @pgclient.Row) -> Rule raise {
  {
    dismiss_stale_approvals: row.get_name("dismiss_stale_approvals"),
    require_last_push_approval: row.get_name("require_last_push_approval"),
    preserve_approvals_on_equivalent_rebase: row.get_name(
      "preserve_approvals_on_equivalent_rebase",
    ),
    check_policy: row.get_name("check_policy"),
    branch: row.get_name("branch"),
    required_approvals: row.get_name("required_approvals"),
    allow_self_approval: row.get_name("allow_self_approval"),
    merge_queue: if row.get_name("merge_queue") {
      Some(queue_policy(row))
    } else {
      None
    },
  }
}

///|
pub async fn lock_rule(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Rule? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
    #|FOR UPDATE
  tx.lock(Branch(repository_id.0, branch))
  tx.query_opt(sql, params=[repository_id.0, branch]).map(decode_rule)
}

///|
pub async fn put_rule(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  approvals : Int64,
  allow_self_approval : Bool,
  merge_queue : @v1.MergeQueuePolicy?,
  dismiss_stale_approvals : Bool,
  require_last_push_approval : Bool,
  preserve_approvals_on_equivalent_rebase : Bool,
  check_policy : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO branch_rule (
    #|  repository_id,
    #|  branch,
    #|  required_approvals,
    #|  allow_self_approval,
    #|  merge_queue,
    #|  queue_build_concurrency,
    #|  queue_timeout_minutes,
    #|  queue_merge_method,
    #|  queue_minimum_batch,
    #|  queue_maximum_batch,
    #|  queue_batch_wait_minutes,
    #|  queue_only_passing, queue_mode, dismiss_stale_approvals, require_last_push_approval,
    #|  preserve_approvals_on_equivalent_rebase, check_policy
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17)
    #|ON CONFLICT (repository_id, branch) DO UPDATE
    #|SET
    #|  required_approvals = excluded.required_approvals,
    #|  allow_self_approval = excluded.allow_self_approval,
    #|  merge_queue = excluded.merge_queue,
    #|  dismiss_stale_approvals = excluded.dismiss_stale_approvals,
    #|  require_last_push_approval = excluded.require_last_push_approval,
    #|  preserve_approvals_on_equivalent_rebase = excluded.preserve_approvals_on_equivalent_rebase,
    #|  check_policy = excluded.check_policy,
    #|  queue_build_concurrency = excluded.queue_build_concurrency,
    #|  queue_timeout_minutes = excluded.queue_timeout_minutes,
    #|  queue_merge_method = excluded.queue_merge_method,
    #|  queue_minimum_batch = excluded.queue_minimum_batch,
    #|  queue_maximum_batch = excluded.queue_maximum_batch,
    #|  queue_batch_wait_minutes = excluded.queue_batch_wait_minutes,
    #|  queue_only_passing = excluded.queue_only_passing,
    #|  queue_mode = excluded.queue_mode
  let queue = merge_queue.unwrap_or(@v1.MergeQueuePolicy::default())
  tx.execute(sql, params=[
    repository_id.0,
    branch,
    approvals,
    allow_self_approval,
    merge_queue is Some(_),
    queue.build_concurrency.0,
    queue.timeout_minutes.0,
    queue.merge_method,
    queue.minimum_batch.0,
    queue.maximum_batch.0,
    queue.batch_wait_minutes.0,
    queue.only_passing,
    queue.effective_queue_mode(),
    dismiss_stale_approvals,
    require_last_push_approval,
    preserve_approvals_on_equivalent_rebase,
    check_policy,
  ])
}

///|
pub async fn delete_rule(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
  tx.execute(sql, params=[repository_id.0, branch])
}

///|
pub async fn clear_checks(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM branch_required_check
    #|WHERE repository_id = $1
    #|  AND branch = $2
  tx.execute(sql, params=[repository_id.0, branch])
}

///|
pub async fn put_check(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  check : @v1.RequiredCheck,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO branch_required_check (repository_id, branch, workflow_path, whole_workflow)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (repository_id, branch, workflow_path) DO UPDATE
    #|SET
    #|  whole_workflow = GREATEST(branch_required_check.whole_workflow, excluded.whole_workflow)
  let (path, kind, name) = check.parts()
  let whole = kind.is_empty()
  let _ = tx.execute(sql, params=[repository_id.0, branch, path, whole])
  if !whole {
    let _ = put_result(tx, repository_id, branch, path, kind, name)
  }
}

///|
async fn put_result(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  path : String,
  kind : String,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO branch_required_result (repository_id, branch, workflow_path, kind, name)
    #|VALUES ($1, $2, $3, $4, $5)
  tx.execute(sql, params=[repository_id.0, branch, path, kind, name])
}

///|
pub async fn refresh_checks(
  tx : @database.DbTransaction,
  invalidate : Int64,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET checks_poll_after = 0,
    #|  check_generation = check_generation + $1
    #|WHERE repository_id = $2
    #|  AND target_branch = $3
    #|  AND status = 'open'
  tx.execute(sql, params=[invalidate, repository_id.0, branch])
}

///|
pub async fn protected_branch(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT branch
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
  client.query_opt(sql, params=[repository_id.0, branch]).map(_ => ())
}

///|
pub async fn list_rules(
  tx : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
) -> Array[Rule] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|ORDER BY branch
  tx.query_all(sql, params=[repository_id.0]).map(decode_rule)
}
