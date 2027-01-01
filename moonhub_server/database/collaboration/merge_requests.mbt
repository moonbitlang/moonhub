///|
pub async fn record_comparison_event(
  tx : @database.DbTransaction,
  range_activity_id : Int64,
  source_changed : Bool,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  range_activity_id = $1,
    #|  workflow_event = CASE
    #|    WHEN $2 AND workflow_event_pending = FALSE THEN 'synchronize'
    #|    ELSE workflow_event
    #|  END,
    #|  workflow_event_pending = FALSE,
    #|  checks_poll_after = 0,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
  tx.execute(sql, params=[range_activity_id, source_changed, merge_id])
}

///|
pub async fn reserve_range_activity(tx : @database.DbTransaction) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT nextval(pg_get_serial_sequence('merge_activity','id')) AS id
  tx.query_one(sql).get_name("id")
}

///|
pub async fn save_comparison(
  tx : @database.DbTransaction,
  merge_id : Int64,
  source_sha : String,
  target_sha : String,
  base_sha : String,
  merge_tree : String,
  block_reason : String,
  review_diff_hash : String?,
  review_patch_id : String?,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request SET head_sha=$2, target_sha=$3, merge_base_sha=$4,
    #|  merge_tree_sha=NULLIF($5, ''), block_reason=$6, test_merge_sha=NULL,
    #|  review_diff_hash=$7, review_patch_id=$8
    #|WHERE id=$1
  tx.execute(sql, params=[
    merge_id, source_sha, target_sha, base_sha, merge_tree, block_reason, review_diff_hash,
    review_patch_id,
  ])
}

///|
pub async fn existing_merge(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source : String,
  target : String,
  source_repository_id~ : @domain.RepositoryId? = None,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_request
    #|WHERE repository_id = $1
    #|  AND COALESCE(source_repository_id, repository_id) = $2
    #|  AND source_branch = $3
    #|  AND target_branch = $4
    #|  AND status = 'open'
  let effective_source = source_repository_id.unwrap_or(repository_id)
  tx
  .query_opt(sql, params=[repository_id.0, effective_source.0, source, target])
  .map(_ => ())
}

///|
pub struct NextMerge {
  number : Int64
}

///|
fn decode_nextmerge(row : @pgclient.Row) -> NextMerge raise {
  { number: row.get_name("number"), }
}

///|
pub async fn next_merge(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> NextMerge {
  let sql =
    // language = SQL
    #|INSERT INTO merge_request_counter (scope_id, last_number)
    #|VALUES ($1, 1)
    #|ON CONFLICT (scope_id) DO UPDATE SET last_number = merge_request_counter.last_number + 1
    #|RETURNING last_number AS number
  decode_nextmerge(tx.query_one(sql, params=[repository_id.0]))
}

///|
pub async fn insert_merge(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  number : Int64,
  actor_id : @domain.UserId,
  title : String,
  description : String,
  source : String,
  target : String,
  draft : Bool,
  issue_id : @ids.IssueId?,
  assignee_id~ : @domain.UserId? = None,
  source_repository_id~ : @domain.RepositoryId? = None,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_request (
    #|  repository_id,
    #|  number,
    #|  author_id,
    #|  title,
    #|  description,
    #|  source_branch,
    #|  target_branch,
    #|  draft,
    #|  issue_id,
    #|  assignee_id,
    #|  source_repository_id
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
    #|RETURNING id
  tx
  .query_one(sql, params=[
    repository_id.0,
    number,
    actor_id.0,
    title,
    description,
    source,
    target,
    draft,
    issue_id.map(id => id.0),
    assignee_id.map(id => id.0),
    source_repository_id.map(id => id.0),
  ])
  .get_name("id")
}

///|
// Preview under the repository lock so the journal can precede creation.
// next_merge allocates and checks this number inside the creation transaction.
pub async fn proposed_number(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE((SELECT last_number FROM merge_request_counter WHERE scope_id=$1),0)+1 AS number
  pool.query_one(sql, params=[repository_id.0]).get_name("number")
}

///|
let select_merge_request_sql : String =
  // language = SQL
  #|SELECT id
  #|FROM merge_request
  #|WHERE repository_id = $1
  #|  AND source_branch = $2
  #|  AND target_branch = $3
  #|  AND status = 'open'
  #|  AND id <> $4

///|
pub async fn conflicting_merge(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source : String,
  target : String,
  merge_id : Int64,
) -> Unit? {
  tx
  .query_opt(select_merge_request_sql, params=[
    repository_id.0,
    source,
    target,
    merge_id,
  ])
  .map(_ => ())
}

///|
pub async fn retarget(
  tx : @database.DbTransaction,
  target : String,
  title : String,
  description : String,
  range_activity_id : Int64,
  changed : Bool,
  merge_id : Int64,
  expected : @ids.MergeEditVersion,
  previous_head : String?,
  assignee_id~ : @domain.UserId? = None,
  update_assignee~ : Bool = false,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  target_branch = $1,
    #|  title = $2,
    #|  description = $3,
    #|  range_activity_id = $4,
    #|  assignee_id = CASE WHEN $11 THEN $10 ELSE assignee_id END,
    #|  edit_version = edit_version + 1,
    #|  check_generation = check_generation + 1,
    #|  checks_poll_after = 0,
    #|  workflow_event = CASE
    #|    WHEN $5 AND workflow_event_pending = FALSE THEN 'synchronize'
    #|    ELSE workflow_event
    #|  END,
    #|  workflow_event_pending = FALSE,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $6
    #|  AND edit_version = $7
    #|  AND head_sha IS NOT DISTINCT FROM $8
    #|  AND status = 'open'
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM merge_job
    #|    WHERE merge_request_id = $9
    #|      AND status IN ('pending', 'running')
    #|  )
  tx.execute(sql, params=[
    target,
    title,
    description,
    range_activity_id,
    changed,
    merge_id,
    expected.0,
    previous_head,
    merge_id,
    assignee_id.map(id => id.0),
    update_assignee,
  ])
}

///|
pub async fn queued(
  client : @database.Database,
  merge_id : Int64,
) -> Identifier? {
  let sql =
    // language = SQL
    #|SELECT q.id
    #|FROM merge_queue_entry q
    #|JOIN merge_job j ON j.merge_request_id = q.merge_request_id
    #|WHERE q.merge_request_id = $1
    #|  AND q.active = TRUE
    #|  AND j.result_sha IS NULL
  client.query_opt(sql, params=[merge_id]).map(decode_identifier)
}

///|
pub async fn edit_merge(
  tx : @database.DbTransaction,
  title : String,
  description : String,
  merge_id : Int64,
  assignee_id~ : @domain.UserId? = None,
  update_assignee~ : Bool = false,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  title = $1,
    #|  description = $2,
    #|  assignee_id = CASE WHEN $5 THEN $4 ELSE assignee_id END,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
  tx.execute(sql, params=[
    title,
    description,
    merge_id,
    assignee_id.map(id => id.0),
    update_assignee,
  ])
}

///|
pub async fn set_merge_assignee(
  tx : @database.DbTransaction,
  assignee_id : @domain.UserId?,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  assignee_id = $1,
    #|  edit_version = edit_version + 1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[assignee_id.map(id => id.0), merge_id])
}

///|
pub async fn set_draft(
  tx : @database.DbTransaction,
  draft : Bool,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  draft = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[draft, merge_id])
}

///|
pub async fn reopen_conflict(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source : String,
  target : String,
  merge_id : Int64,
) -> Unit? {
  tx
  .query_opt(select_merge_request_sql, params=[
    repository_id.0,
    source,
    target,
    merge_id,
  ])
  .map(_ => ())
}

///|
pub async fn set_merge_status(
  tx : @database.DbTransaction,
  status : String,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  status = $1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $2
  tx.execute(sql, params=[status, merge_id])
}

///|
pub async fn advance_edit(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET edit_version = edit_version + 1
    #|WHERE id = $1
  tx.execute(sql, params=[merge_id])
}

///|
pub async fn dismiss_approvals(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reason : String,
  only_stale~ : Bool = false,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_review (merge_request_id, user_id, commit_sha, merge_base_sha,
    #|  target_branch, decision, dismissal_reason)
    #|SELECT d.merge_request_id, d.user_id, d.commit_sha, d.merge_base_sha,
    #|  d.target_branch, 'dismissed', $2
    #|FROM merge_review_status d
    #|WHERE d.merge_request_id = $1 AND d.decision = 'approved'
    #|  AND (NOT $3 OR NOT d.range_valid)
  tx.execute(sql, params=[merge_id, reason, only_stale])
}

///|
pub async fn advance_checks(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET check_generation = check_generation + 1,
    #|  checks_poll_after = 0
    #|WHERE id = $1
  tx.execute(sql, params=[merge_id])
}

///|
pub async fn request_review_event(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET workflow_event = 'reopened',
    #|  workflow_event_pending = TRUE
    #|WHERE id = $1
  tx.execute(sql, params=[merge_id])
}

///|
pub async fn review_access(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT user_id
    #|FROM collaboration_access
    #|WHERE repository_id = $1
    #|  AND user_id = $2
    #|  AND contributor
  tx.query_opt(sql, params=[repository_id.0, actor_id.0]).map(_ => ())
}

///|
pub async fn lock_merge(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  merge_id : Int64,
) -> MergeRequest {
  let sql =
    // language = SQL
    $|\{merge_request_select}
    #|WHERE m.repository_id = $1
    #|  AND m.id = $2
    #|FOR UPDATE OF m
  MergeRequest::from_row(tx.query_one(sql, params=[repository_id.0, merge_id]))
}

///|
let select_branch_rule_sql : String =
  // language = SQL
  #|SELECT branch
  #|FROM branch_rule
  #|WHERE repository_id = $1
  #|  AND branch = $2
  #|  AND allow_self_approval = TRUE

///|
pub async fn allow_self(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Unit? {
  tx
  .query_opt(select_branch_rule_sql, params=[repository_id.0, target])
  .map(_ => ())
}

///|
pub async fn submit_review(
  tx : @database.DbTransaction,
  merge_id : Int64,
  actor_id : @domain.UserId,
  decision : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_review (merge_request_id, user_id, commit_sha, merge_base_sha,
    #|  target_branch, decision, dismissed_by, dismissal_reason, review_diff_hash, review_patch_id, push_key)
    #|SELECT m.id, $2, m.head_sha, m.merge_base_sha, m.target_branch,
    #|  CASE $3 WHEN 'withdrawn' THEN 'dismissed' WHEN 'comment' THEN 'commented' ELSE $3 END,
    #|  CASE WHEN $3 = 'withdrawn' THEN $2::bigint END,
    #|  CASE WHEN $3 = 'withdrawn' THEN 'withdrawn' END, m.review_diff_hash, m.review_patch_id, p.source_key
    #|FROM merge_request m
    #|LEFT JOIN repository_last_push p ON p.repository_id=m.repository_id AND p.branch=m.source_branch
    #|WHERE m.id = $1 AND m.head_sha IS NOT NULL
  tx.execute(sql, params=[merge_id, actor_id.0, decision])
}

///|
pub struct CarriedApproval {
  user_id : @domain.UserId
  from_commit_sha : String
  from_merge_base_sha : String
}

///|
fn decode_carried_approval(row : @pgclient.Row) -> CarriedApproval raise {
  {
    user_id: @ids.Id::new(row.get_name("user_id")),
    from_commit_sha: row.get_name("carried_from_commit_sha"),
    from_merge_base_sha: row.get_name("carried_from_merge_base_sha"),
  }
}

///|
pub async fn branch_preserves_equivalent_approvals(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
    #|  AND preserve_approvals_on_equivalent_rebase = TRUE
  tx.query_opt(sql, params=[repository_id.0, branch]) is Some(_)
}

///|
pub async fn carry_forward_equivalent_approvals(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Array[CarriedApproval] {
  let sql =
    // language = SQL
    #|WITH candidates AS (
    #|  SELECT DISTINCT ON (r.user_id)
    #|    r.user_id,
    #|    r.commit_sha AS from_commit_sha,
    #|    r.merge_base_sha AS from_merge_base_sha,
    #|    r.decision,
    #|    r.target_branch AS old_target_branch,
    #|    r.review_patch_id AS old_patch_id
    #|  FROM merge_review r
    #|  WHERE r.merge_request_id = $1
    #|    AND r.decision NOT IN ('pending', 'commented')
    #|  ORDER BY r.user_id, r.id DESC
    #|),
    #|eligible AS (
    #|  SELECT
    #|    m.id AS merge_request_id,
    #|    c.user_id,
    #|    m.head_sha AS commit_sha,
    #|    m.merge_base_sha,
    #|    m.target_branch,
    #|    m.review_diff_hash,
    #|    m.review_patch_id,
    #|    p.source_key AS push_key,
    #|    c.from_commit_sha,
    #|    c.from_merge_base_sha
    #|  FROM candidates c
    #|  JOIN merge_request m ON m.id = $1
    #|  JOIN branch_rule b ON b.repository_id = m.repository_id AND b.branch = m.target_branch
    #|  JOIN collaboration_access a ON a.repository_id = m.repository_id AND a.user_id = c.user_id AND a.contributor
    #|  LEFT JOIN repository_last_push p ON p.repository_id = m.repository_id AND p.branch = m.source_branch
    #|  WHERE c.decision = 'approved'
    #|    AND b.preserve_approvals_on_equivalent_rebase = TRUE
    #|    AND m.head_sha IS NOT NULL
    #|    AND m.merge_base_sha IS NOT NULL
    #|    AND m.review_patch_id IS NOT NULL
    #|    AND c.old_patch_id IS NOT NULL
    #|    AND c.old_patch_id = m.review_patch_id
    #|    AND NOT (
    #|      c.from_commit_sha = m.head_sha
    #|      AND c.from_merge_base_sha = m.merge_base_sha
    #|      AND c.old_target_branch = m.target_branch
    #|    )
    #|    AND (c.user_id <> m.author_id OR b.allow_self_approval = TRUE)
    #|    AND (
    #|      b.require_last_push_approval IS NOT TRUE
    #|      OR (p.actor_id IS NOT NULL AND p.actor_id <> c.user_id AND p.new_sha = m.head_sha)
    #|    )
    #|)
    #|INSERT INTO merge_review (
    #|  merge_request_id, user_id, commit_sha, merge_base_sha,
    #|  target_branch, decision, review_diff_hash, review_patch_id, push_key,
    #|  carried_from_commit_sha, carried_from_merge_base_sha
    #|)
    #|SELECT
    #|  merge_request_id, user_id, commit_sha, merge_base_sha,
    #|  target_branch, 'approved', review_diff_hash, review_patch_id, push_key,
    #|  from_commit_sha, from_merge_base_sha
    #|FROM eligible
    #|RETURNING user_id, carried_from_commit_sha, carried_from_merge_base_sha
  tx.query_all(sql, params=[merge_id]).map(decode_carried_approval)
}

///|
pub async fn latest_carried_approval(
  client : @database.Database,
  merge_id : Int64,
  user_id : @domain.UserId,
) -> CarriedApproval? {
  let sql =
    // language = SQL
    #|SELECT user_id, carried_from_commit_sha, carried_from_merge_base_sha
    #|FROM merge_review
    #|WHERE merge_request_id = $1
    #|  AND user_id = $2
    #|  AND decision = 'approved'
    #|  AND carried_from_commit_sha IS NOT NULL
    #|  AND carried_from_merge_base_sha IS NOT NULL
    #|ORDER BY id DESC
    #|LIMIT 1
  client
  .query_opt(sql, params=[merge_id, user_id.0])
  .map(decode_carried_approval)
}

///|
pub struct Decision {
  decision : String
}

///|
fn decode_decision(row : @pgclient.Row) -> Decision raise {
  { decision: row.get_name("decision"), }
}

///|
pub async fn decisions(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  merge_id : Int64,
) -> Array[Decision] {
  let sql =
    // language = SQL
    #|SELECT d.decision
    #|FROM merge_effective_review d
    #|WHERE d.repository_id = $1 AND d.merge_request_id = $2
  client.query_all(sql, params=[repository_id.0, merge_id]).map(decode_decision)
}

///|
pub async fn self_allowed(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Unit? {
  client
  .query_opt(select_branch_rule_sql, params=[repository_id.0, target])
  .map(_ => ())
}

///|
pub async fn open_merge_using_branch(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_request
    #|WHERE repository_id = $1
    #|  AND status = 'open'
    #|  AND (source_branch = $2 OR target_branch = $2)
    #|LIMIT 1
  client.query_opt(sql, params=[repository_id.0, branch]).map(_ => ())
}

///|
pub async fn open_merge_using_branch_tx(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_request
    #|WHERE repository_id = $1
    #|  AND status = 'open'
    #|  AND (source_branch = $2 OR target_branch = $2)
    #|LIMIT 1
  tx.query_opt(sql, params=[repository_id.0, branch]).map(_ => ())
}

///|
pub struct Approvals {
  required_approvals : Int64
}

///|
fn decode_approvals(row : @pgclient.Row) -> Approvals raise {
  { required_approvals: row.get_name("required_approvals"), }
}

///|
pub async fn approvals(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Approvals? {
  let sql =
    // language = SQL
    #|SELECT CASE WHEN require_last_push_approval THEN 1 ELSE required_approvals END AS required_approvals
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
  client.query_opt(sql, params=[repository_id.0, branch]).map(decode_approvals)
}

///|
pub async fn request_comparison(
  client : @database.Database,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  comparison_requested = GREATEST(comparison_requested, comparison_processed + 1),
    #|  comparison_poll_after = 0
    #|WHERE id = $1
    #|  AND status = 'open'
  client.execute(sql, params=[merge_id])
}

///|
pub async fn queue_enabled(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT branch
    #|FROM branch_rule
    #|WHERE repository_id = $1
    #|  AND branch = $2
    #|  AND merge_queue = TRUE
  tx.lock(Branch(repository_id.0, target))
  tx.query_opt(sql, params=[repository_id.0, target]).map(_ => ())
}

///|
pub async fn enqueue_job(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  actor_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_job (merge_request_id, actor_id)
    #|SELECT id, $2 FROM merge_request
    #|WHERE id = $1 AND head_sha = $3 AND target_branch = $4 AND edit_version = $5 AND check_generation = $6
    #|ON CONFLICT (merge_request_id) DO UPDATE
    #|SET
    #|  actor_id = excluded.actor_id,
    #|  job_id = DEFAULT,
    #|  expected_head_sha = excluded.expected_head_sha,
    #|  expected_target_branch = excluded.expected_target_branch,
    #|  expected_edit_version = excluded.expected_edit_version,
    #|  expected_push_key = excluded.expected_push_key,
    #|  publication_target_sha = NULL, publication_order = NULL,
    #|  status = 'pending',
    #|  result_sha = NULL,
    #|  last_error = NULL,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_job.status = 'failed'
  tx.execute(sql, params=[
    mr.id,
    actor_id.0,
    mr.head_sha,
    mr.target,
    mr.edit_version.0,
    mr.check_generation,
  ])
}

///|
pub async fn priority(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(MIN(q.priority), 0) AS priority
    #|FROM merge_queue_entry q
    #|JOIN merge_request m ON m.id = q.merge_request_id
    #|WHERE m.repository_id = $1
    #|  AND COALESCE(q.queue_target_branch, m.target_branch) = $2
    #|  AND q.active = TRUE
  tx.query_one(sql, params=[repository_id.0, target]).get_name("priority")
}

///|
pub async fn enqueue_merge(
  tx : @database.DbTransaction,
  merge_id : Int64,
  priority : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_queue_entry (merge_request_id, priority)
    #|VALUES ($1, $2)
  tx.execute(sql, params=[merge_id, priority])
}

///|
pub async fn enqueue_stacked_merge(
  tx : @database.DbTransaction,
  merge_id : Int64,
  priority : Int64,
  queue_target_branch : String,
  stack_root_entry_id : Int64?,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_queue_entry (
    #|  merge_request_id, priority, queue_target_branch, stack_root_entry_id
    #|)
    #|VALUES ($1, $2, $3, $4)
    #|RETURNING id
  tx
  .query_one(sql, params=[
    merge_id, priority, queue_target_branch, stack_root_entry_id,
  ])
  .get_name("id")
}

///|
pub async fn set_entry_stack_root(
  tx : @database.DbTransaction,
  entry_id : Int64,
  root_entry_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET stack_root_entry_id = $2
    #|WHERE id = $1
  tx.execute(sql, params=[entry_id, root_entry_id])
}
