///|
pub async fn set_revision(
  tx : @database.DbTransaction,
  version : Int64,
  source_changed : Bool,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  current_version = $1,
    #|  workflow_event = CASE
    #|    WHEN $2 AND workflow_event_pending = FALSE THEN 'synchronize'
    #|    ELSE workflow_event
    #|  END,
    #|  workflow_event_pending = FALSE,
    #|  checks_poll_after = 0,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
  tx.execute(sql, params=[version, source_changed, merge_id])
}

///|
pub async fn insert_revision(
  tx : @database.DbTransaction,
  merge_id : Int64,
  version : Int64,
  target_branch : String,
  source_sha : String,
  target_sha : String,
  base_sha : String,
  merge_tree : String,
  block_reason : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_revision (
    #|  merge_request_id,
    #|  version,
    #|  target_branch,
    #|  source_sha,
    #|  target_sha,
    #|  base_sha,
    #|  merge_tree,
    #|  block_reason
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
  tx.execute(sql, params=[
    merge_id, version, target_branch, source_sha, target_sha, base_sha, merge_tree,
    block_reason,
  ])
}

///|
pub async fn existing_merge(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source : String,
  target : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_request
    #|WHERE repository_id = $1
    #|  AND source_branch = $2
    #|  AND target_branch = $3
    #|  AND status = 'open'
  tx.query_opt(sql, params=[repository_id.0, source, target]).map(_ => ())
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
    #|  issue_id
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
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
  ])
  .get_name("id")
}

///|
pub async fn discard_merge(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  number : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_request
    #|WHERE repository_id = $1
    #|  AND number = $2
    #|  AND current_version = 0
  client.execute(sql, params=[repository_id.0, number])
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
  version : Int64,
  changed : Bool,
  merge_id : Int64,
  expected : @ids.MergeEditVersion,
  source_version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  target_branch = $1,
    #|  title = $2,
    #|  description = $3,
    #|  current_version = $4,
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
    #|  AND current_version = $8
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
    version,
    changed,
    merge_id,
    expected.0,
    source_version,
    merge_id,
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
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  title = $1,
    #|  description = $2,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
  tx.execute(sql, params=[title, description, merge_id])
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
pub async fn clear_reviews(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_review
    #|WHERE merge_request_id = $1
    #|  AND decision = 'approved'
  tx.execute(sql, params=[merge_id])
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
    #|SELECT u.id
    #|FROM "user" AS u
    #|JOIN repository AS r ON r.id = $1
    #|LEFT JOIN team_member AS tm ON tm.team_id = r.team_id
    #|  AND tm.user_id = u.id
    #|WHERE u.id = $2
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member'))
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
  version : Int64,
  decision : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_review (merge_request_id, user_id, version, decision)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT (merge_request_id, user_id) DO UPDATE
    #|SET version = excluded.version,
    #|  decision = excluded.decision
  tx.execute(sql, params=[merge_id, actor_id.0, version, decision])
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
  team_id : Int64,
  merge_id : Int64,
  version : Int64,
  author_id : @domain.UserId,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Array[Decision] {
  let sql =
    // language = SQL
    #|SELECT r.decision
    #|FROM merge_review AS r
    #|JOIN "user" AS u ON u.id = r.user_id
    #|LEFT JOIN team_member AS tm ON tm.user_id = u.id
    #|  AND tm.team_id = $1
    #|WHERE r.merge_request_id = $2
    #|  AND r.version = $3
    #|  AND (
    #|    u.id <> $4
    #|    OR (
    #|      r.decision = 'approved'
    #|      AND EXISTS (
    #|        SELECT 1
    #|        FROM branch_rule b
    #|        WHERE b.repository_id = $5
    #|          AND b.branch = $6
    #|          AND b.allow_self_approval = TRUE
    #|      )
    #|    )
    #|  )
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin', 'member'))
  client
  .query_all(sql, params=[
    team_id,
    merge_id,
    version,
    author_id.0,
    repository_id.0,
    target,
  ])
  .map(decode_decision)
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
    #|SELECT required_approvals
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
  merge_id : Int64,
  actor_id : @domain.UserId,
  version : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_job (merge_request_id, actor_id, version)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT (merge_request_id) DO UPDATE
    #|SET
    #|  actor_id = excluded.actor_id,
    #|  version = excluded.version,
    #|  status = 'pending',
    #|  result_sha = NULL,
    #|  last_error = NULL,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_job.status = 'failed'
  tx.execute(sql, params=[merge_id, actor_id.0, version])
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
    #|  AND m.target_branch = $2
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
