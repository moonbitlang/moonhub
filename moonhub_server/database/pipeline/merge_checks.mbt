///|
pub async fn cancel_merge_runs(
  tx : @database.DbTransaction,
  merge_request_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_current_run SET cancel_requested = 1, updated_at = datetime('now') WHERE merge_check_id IN (SELECT id FROM merge_check WHERE merge_request_id = ?) AND status <> 'completed' AND cancel_requested = 0",
    params=[merge_request_id],
  )
}

///|
pub struct CheckId {
  id : Int64
}

///|
fn decode_check_id(row : @database.DbRow) -> CheckId raise {
  { id: row.get_name("id"), }
}

///|
pub async fn obsolete_checks(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[CheckId] {
  tx
  .query_all(
    "SELECT c.id FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id WHERE m.id = ? AND (m.status <> 'open' OR m.draft = 1 OR c.version <> m.current_version OR c.generation <> m.check_generation OR (c.automatic = 0 AND NOT EXISTS (SELECT 1 FROM branch_required_check b WHERE b.repository_id = m.repository_id AND b.branch = m.target_branch AND b.workflow_path = c.workflow_path))) AND c.state IN ('pending', 'awaiting_approval', 'queued', 'running', 'error')",
    params=[id],
  )
  .map(decode_check_id)
}

///|
pub struct CheckRunId {
  id : @ids.RunId
}

///|
fn decode_check_run_id(row : @database.DbRow) -> CheckRunId raise {
  { id: row.get_name("id"), }
}

///|
pub async fn active_check_runs(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[CheckRunId] {
  tx
  .query_all(
    "SELECT id FROM pipeline_current_run WHERE merge_check_id = ? AND status <> 'completed'",
    params=[id],
  )
  .map(decode_check_run_id)
}

///|
pub async fn retire_check(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(
    "UPDATE merge_check SET state = 'completed', conclusion = 'cancelled' WHERE id = ? AND state IN ('pending', 'awaiting_approval', 'error')",
    params=[id],
  )
}

///|
pub async fn mark_check_queued(
  client : @database.DbClient,
  check_id : Int64,
  id : @ids.RepositoryId,
  target : String,
) -> Int32 {
  client.execute(
    "UPDATE merge_check SET state = 'completed', conclusion = 'skipped', last_error = '' WHERE id = ? AND state = 'pending' AND run_number IS NULL AND EXISTS (SELECT 1 FROM branch_rule WHERE repository_id = ? AND branch = ? AND merge_queue = 1)",
    params=[check_id, id, target],
  )
}

///|
pub async fn may_approve_check(
  client : @database.DbClient,
  check_id : Int64,
  id : @ids.UserId,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM merge_check WHERE id = ? AND state = 'pending' AND run_number IS NULL AND requested_by_user_id = ?",
    params=[check_id, id],
  )
  .map(_ => ())
}

///|
pub async fn lock_check_approval(
  tx : @database.DbTransaction,
  check_id : Int64,
  id : @ids.UserId,
) -> Unit? {
  tx
  .query_opt(
    "SELECT c.id FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id WHERE c.id = ? AND c.state = 'pending' AND c.run_number IS NULL AND m.status = 'open' AND m.draft = 0 AND c.version = m.current_version AND c.generation = m.check_generation AND c.requested_by_user_id = ? AND m.comparison_requested = m.comparison_processed AND m.comparison_state = 'current'",
    params=[check_id, id],
  )
  .map(_ => ())
}

///|
pub async fn defer_check(
  client : @database.DbClient,
  id : Int64,
  version : Int64,
  generation : Int64,
  requested : Int64,
  deadline : Int64,
) -> Int32 {
  client.execute(
    (
      #|UPDATE merge_request
      #|SET checks_poll_after = MIN(checks_poll_after, CAST(strftime('%s', 'now') AS BIGINT) + 1)
      #|WHERE id = ? AND current_version = ? AND check_generation = ?
      #|  AND comparison_requested = ? AND checks_poll_after = ?
    ),
    params=[id, version, generation, requested, deadline],
  )
}

///|
pub struct CheckCandidate {
  id : Int64
  repository_id : @ids.RepositoryId
  team_id : Int64
  owner : String
  name : String
  number : Int64
}

///|
fn decode_check_candidate(row : @database.DbRow) -> CheckCandidate raise {
  {
    id: row.get_name("id"),
    repository_id: row.get_name("repository_id"),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    number: row.get_name("number"),
  }
}

///|
pub async fn next_check(client : @database.DbClient) -> CheckCandidate? {
  client
  .query_opt(
    (
      #|SELECT m.id, m.number, r.id AS repository_id, r.team_id, r.name, t.name_key AS owner
      #|FROM merge_request m JOIN repository r ON r.id = m.repository_id JOIN team t ON t.id = r.team_id
      #|WHERE r.ready = 1 AND m.checks_poll_after <= CAST(strftime('%s', 'now') AS BIGINT)
      #|  AND ((m.status = 'open' AND m.draft = 0) OR EXISTS (
      #|    SELECT 1 FROM merge_check c WHERE c.merge_request_id = m.id
      #|      AND (c.state IN ('pending', 'queued', 'running', 'awaiting_approval') OR EXISTS (
      #|        SELECT 1 FROM pipeline_current_run p WHERE p.merge_check_id = c.id AND p.status <> 'completed' AND p.cancel_requested = 1
      #|      ))
      #|  ))
      #|ORDER BY m.checks_poll_after, m.id LIMIT 1
    ),
  )
  .map(decode_check_candidate)
}

///|
pub struct CheckClaim {
  id : Int64
  current_version : Int64
  check_generation : Int64
  comparison_requested : Int64
  checks_poll_after : Int64
}

///|
fn decode_check_claim(row : @database.DbRow) -> CheckClaim raise {
  {
    id: row.get_name("id"),
    current_version: row.get_name("current_version"),
    check_generation: row.get_name("check_generation"),
    comparison_requested: row.get_name("comparison_requested"),
    checks_poll_after: row.get_name("checks_poll_after"),
  }
}

///|
pub async fn claim_check(
  client : @database.DbClient,
  id : Int64,
) -> CheckClaim? {
  client
  .query_opt(
    (
      #|UPDATE merge_request SET checks_poll_after = CAST(strftime('%s', 'now') AS BIGINT) + 5
      #|WHERE id = ? AND checks_poll_after <= CAST(strftime('%s', 'now') AS BIGINT)
      #|RETURNING id, current_version, check_generation, comparison_requested, checks_poll_after
    ),
    params=[id],
  )
  .map(decode_check_claim)
}

///|
let pending_cancellations_sql : String = "SELECT p.id FROM merge_check c JOIN pipeline_current_run p ON p.merge_check_id = c.id WHERE c.merge_request_id = ? AND p.status <> 'completed' AND p.cancel_requested = 1"

///|
pub async fn has_cancellations(
  client : @database.DbClient,
  id : Int64,
) -> Unit? {
  client
  .query_opt(pending_cancellations_sql + " LIMIT 1", params=[id])
  .map(_ => ())
}

///|
pub async fn pending_cancellations(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[CheckRunId] {
  tx.query_all(pending_cancellations_sql, params=[id]).map(decode_check_run_id)
}

///|
pub async fn merge_workflow_event(
  client : @database.DbClient,
  id : Int64,
) -> String {
  client
  .query_one("SELECT workflow_event FROM merge_request WHERE id = ?", params=[
    id,
  ])
  .get_name("workflow_event")
}

///|
pub struct PendingCheck {
  id : Int64
  name_key : String
  workflow_path : String
  requested_by_user_id : Int64
}

///|
fn decode_pending_check(row : @database.DbRow) -> PendingCheck raise {
  {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    workflow_path: row.get_name("workflow_path"),
    requested_by_user_id: row.get_name("requested_by_user_id"),
  }
}

///|
pub async fn queued_checks(
  client : @database.DbClient,
  id : Int64,
) -> Array[PendingCheck] {
  client
  .query_all(
    "SELECT c.id, c.workflow_path, c.requested_by_user_id, u.name_key FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id JOIN \"user\" u ON u.id = c.requested_by_user_id WHERE m.id = ? AND m.status = 'open' AND m.draft = 0 AND c.version = m.current_version AND c.generation = m.check_generation AND c.state = 'pending' AND c.retry_after <= CAST(strftime('%s', 'now') AS BIGINT) ORDER BY c.id LIMIT 16",
    params=[id],
  )
  .map(decode_pending_check)
}

///|
pub async fn fail_check(
  client : @database.DbClient,
  message : String,
  check_id : Int64,
  requested_by_user_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_check SET state = 'error', last_error = ? WHERE id = ? AND state = 'pending' AND requested_by_user_id = ?",
    params=[message, check_id, requested_by_user_id],
  )
}

///|
pub struct CheckRerun {
  status : String
  draft : Bool
  current_check : Bool
  enabled : Bool
  merging : Bool
  run_status : String
  run_number : @ids.RunNumber
  number : Int64
}

///|
fn decode_check_rerun(row : @database.DbRow) -> CheckRerun raise {
  {
    status: row.get_name("status"),
    draft: row.get_name("draft"),
    current_check: row.get_name("current_check"),
    enabled: row.get_name("enabled"),
    merging: row.get_name("merging"),
    run_status: row.get_name("run_status"),
    run_number: row.get_name("run_number"),
    number: row.get_name("number"),
  }
}

///|
pub async fn rerun_check(
  tx : @database.DbReadSnapshot,
  check_id : Int64,
  repository_id : @ids.RepositoryId,
) -> CheckRerun? {
  tx
  .query_opt(
    (
      #|SELECT m.number, m.status, m.draft, c.run_number, p.status AS run_status,
      #|  c.version = m.current_version AND c.generation = m.check_generation AS current_check,
      #|  EXISTS (SELECT 1 FROM merge_job j WHERE j.merge_request_id = m.id AND j.status IN ('pending', 'running')) AS merging,
      #|  c.automatic = 1 OR EXISTS (SELECT 1 FROM branch_required_check b WHERE b.repository_id = m.repository_id AND b.branch = m.target_branch AND b.workflow_path = c.workflow_path) AS enabled
      #|FROM merge_check c
      #|JOIN merge_request m ON m.id = c.merge_request_id
      #|JOIN pipeline_current_run p ON p.repository_id = m.repository_id AND p.number = c.run_number AND p.merge_check_id = c.id
      #|WHERE c.id = ? AND m.repository_id = ?
    ),
    params=[check_id, repository_id],
  )
  .map(decode_check_rerun)
}
