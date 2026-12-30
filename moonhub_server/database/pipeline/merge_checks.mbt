///|
pub async fn cancel_merge_runs(
  tx : @database.DbTransaction,
  merge_request_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_current_run
    #|SET
    #|  cancel_requested = TRUE,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_check_id IN (
    #|  SELECT id
    #|  FROM merge_check
    #|  WHERE merge_request_id = $1
    #|)
    #|  AND status <> 'completed'
    #|  AND cancel_requested = FALSE
  tx.execute(sql, params=[merge_request_id])
}

///|
pub struct CheckId {
  id : Int64
}

///|
fn decode_check_id(row : @pgclient.Row) -> CheckId raise {
  { id: row.get_name("id"), }
}

///|
let obsolete_checks_sql : String =
  // language = SQL
  #|SELECT c.id
  #|FROM merge_check c
  #|JOIN merge_request m ON m.id = c.merge_request_id
  #|WHERE m.id = $1
  #|  AND (
  #|    m.status <> 'open'
  #|    OR m.draft = TRUE
  #|    OR c.version <> m.current_version
  #|    OR c.generation <> m.check_generation
  #|    OR (
  #|      c.automatic = FALSE
  #|      AND NOT EXISTS (
  #|        SELECT 1
  #|        FROM branch_required_check b
  #|        WHERE b.repository_id = m.repository_id
  #|          AND b.branch = m.target_branch
  #|          AND b.workflow_path = c.workflow_path
  #|      )
  #|    )
  #|  )
  #|  AND c.state IN ('pending', 'awaiting_approval', 'queued', 'running', 'error')

///|
pub async fn has_obsolete_checks(
  client : @database.Database,
  id : Int64,
) -> Bool {
  let sql =
    // language = SQL
    $|\{obsolete_checks_sql}
    #|LIMIT 1
  client.query_opt(sql, params=[id]) is Some(_)
}

///|
pub async fn obsolete_checks(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[CheckId] {
  tx.query_all(obsolete_checks_sql, params=[id]).map(decode_check_id)
}

///|
pub struct CheckRunId {
  id : @ids.RunId
}

///|
fn decode_check_run_id(row : @pgclient.Row) -> CheckRunId raise {
  { id: @ids.Id::new(row.get_name("id")), }
}

///|
pub async fn active_check_runs(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[CheckRunId] {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_current_run
    #|WHERE merge_check_id = $1
    #|  AND status <> 'completed'
  tx.query_all(sql, params=[id]).map(decode_check_run_id)
}

///|
pub async fn may_approve_check(
  client : @database.Database,
  check_id : Int64,
  id : @ids.UserId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_check
    #|WHERE id = $1
    #|  AND state = 'pending'
    #|  AND run_number IS NULL
    #|  AND requested_by_user_id = $2
  client.query_opt(sql, params=[check_id, id.0]).map(_ => ())
}

///|
pub async fn lock_check_approval(
  tx : @database.DbTransaction,
  check_id : Int64,
  id : @ids.UserId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT c.id
    #|FROM merge_check c
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|WHERE c.id = $1
    #|  AND c.state = 'pending'
    #|  AND c.run_number IS NULL
    #|  AND m.status = 'open'
    #|  AND m.draft = FALSE
    #|  AND c.version = m.current_version
    #|  AND c.generation = m.check_generation
    #|  AND c.requested_by_user_id = $2
    #|  AND m.comparison_requested = m.comparison_processed
    #|  AND m.comparison_state = 'current'
  tx.query_opt(sql, params=[check_id, id.0]).map(_ => ())
}

///|
pub async fn defer_check(
  client : @database.Database,
  id : Int64,
  version : Int64,
  generation : Int64,
  requested : Int64,
  deadline : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  checks_poll_after = LEAST(checks_poll_after, floor(extract(epoch FROM clock_timestamp()))::bigint + 1)
    #|WHERE id = $1
    #|  AND current_version = $2
    #|  AND check_generation = $3
    #|  AND comparison_requested = $4
    #|  AND checks_poll_after = $5
  client.execute(sql, params=[id, version, generation, requested, deadline])
}

///|
pub async fn finish_check(
  client : @database.Database,
  id : Int64,
  version : Int64,
  generation : Int64,
  requested : Int64,
  deadline : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  checks_poll_after = GREATEST(
    #|    checks_poll_after,
    #|    LEAST(
    #|      floor(extract(epoch FROM clock_timestamp()))::bigint + 60,
    #|      COALESCE((
    #|        SELECT MIN(
    #|          GREATEST(
    #|            c.retry_after,
    #|            floor(extract(epoch FROM clock_timestamp()))::bigint + 1
    #|          )
    #|        )
    #|        FROM merge_check c
    #|        WHERE c.merge_request_id = merge_request.id
    #|          AND c.version = merge_request.current_version
    #|          AND c.generation = merge_request.check_generation
    #|          AND c.state = 'pending'
    #|      ), floor(extract(epoch FROM clock_timestamp()))::bigint + 60)
    #|    )
    #|  )
    #|WHERE id = $1
    #|  AND current_version = $2
    #|  AND check_generation = $3
    #|  AND comparison_requested = $4
    #|  AND checks_poll_after = $5
  client.execute(sql, params=[id, version, generation, requested, deadline])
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
fn decode_check_candidate(row : @pgclient.Row) -> CheckCandidate raise {
  {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    number: row.get_name("number"),
  }
}

///|
pub async fn next_check(client : @database.Database) -> CheckCandidate? {
  let sql =
    // language = SQL
    #|SELECT m.id, m.number, r.id AS repository_id, r.team_id, r.name,
    #|  t.name_key AS owner
    #|FROM merge_request m
    #|JOIN repository r ON r.id = m.repository_id
    #|JOIN team t ON t.id = r.team_id
    #|WHERE r.ready = TRUE
    #|  AND m.checks_poll_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|  AND (
    #|    (m.status = 'open' AND m.draft = FALSE)
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM merge_check c
    #|      WHERE c.merge_request_id = m.id
    #|        AND (
    #|          c.state IN ('pending', 'queued', 'running', 'awaiting_approval')
    #|          OR EXISTS (
    #|            SELECT 1
    #|            FROM pipeline_current_run p
    #|            WHERE p.merge_check_id = c.id
    #|              AND p.status <> 'completed'
    #|              AND p.cancel_requested = TRUE
    #|          )
    #|        )
    #|    )
    #|  )
    #|ORDER BY m.checks_poll_after, m.id
    #|LIMIT 1
  client.query_opt(sql).map(decode_check_candidate)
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
fn decode_check_claim(row : @pgclient.Row) -> CheckClaim raise {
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
  client : @database.Database,
  id : Int64,
) -> CheckClaim? {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET checks_poll_after = floor(extract(epoch FROM clock_timestamp()))::bigint + 5
    #|WHERE id = $1
    #|  AND checks_poll_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|RETURNING id, current_version, check_generation, comparison_requested, checks_poll_after
  client.query_opt(sql, params=[id]).map(decode_check_claim)
}

///|
let pending_cancellations_sql : String =
  // language = SQL
  #|SELECT p.id
  #|FROM merge_check c
  #|JOIN pipeline_current_run p ON p.merge_check_id = c.id
  #|WHERE c.merge_request_id = $1
  #|  AND p.status <> 'completed'
  #|  AND p.cancel_requested = TRUE

///|
pub async fn has_cancellations(
  client : @database.Database,
  id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    $|\{pending_cancellations_sql}
    #|LIMIT 1
  client.query_opt(sql, params=[id]).map(_ => ())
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
  client : @database.Database,
  id : Int64,
) -> String {
  let sql =
    // language = SQL
    #|SELECT workflow_event
    #|FROM merge_request
    #|WHERE id = $1
  client.query_one(sql, params=[id]).get_name("workflow_event")
}

///|
pub struct PendingCheck {
  id : Int64
  name_key : String
  workflow_path : String
  requested_by_user_id : Int64
}

///|
fn decode_pending_check(row : @pgclient.Row) -> PendingCheck raise {
  {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    workflow_path: row.get_name("workflow_path"),
    requested_by_user_id: row.get_name("requested_by_user_id"),
  }
}

///|
pub async fn queued_checks(
  client : @database.Database,
  id : Int64,
) -> Array[PendingCheck] {
  let sql =
    // language = SQL
    #|SELECT c.id, c.workflow_path, c.requested_by_user_id, u.name_key
    #|FROM merge_check c
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|JOIN "user" u ON u.id = c.requested_by_user_id
    #|WHERE m.id = $1
    #|  AND m.status = 'open'
    #|  AND m.draft = FALSE
    #|  AND c.version = m.current_version
    #|  AND c.generation = m.check_generation
    #|  AND c.state = 'pending'
    #|  AND c.retry_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|ORDER BY c.id
    #|LIMIT 16
  client.query_all(sql, params=[id]).map(decode_pending_check)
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
fn decode_check_rerun(row : @pgclient.Row) -> CheckRerun raise {
  {
    status: row.get_name("status"),
    draft: row.get_name("draft"),
    current_check: row.get_name("current_check"),
    enabled: row.get_name("enabled"),
    merging: row.get_name("merging"),
    run_status: row.get_name("run_status"),
    run_number: @ids.Id::new(row.get_name("run_number")),
    number: row.get_name("number"),
  }
}

///|
pub async fn rerun_check(
  tx : @database.DbReadSnapshot,
  check_id : Int64,
  repository_id : @ids.RepositoryId,
) -> CheckRerun? {
  let sql =
    // language = SQL
    #|SELECT
    #|  m.number,
    #|  m.status,
    #|  m.draft,
    #|  c.run_number,
    #|  p.status AS run_status,
    #|  c.version = m.current_version
    #|  AND c.generation = m.check_generation AS current_check,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM merge_job j
    #|    WHERE j.merge_request_id = m.id
    #|      AND j.status IN ('pending', 'running')
    #|  ) AS merging,
    #|  c.automatic = TRUE
    #|  OR EXISTS (
    #|    SELECT 1
    #|    FROM branch_required_check b
    #|    WHERE b.repository_id = m.repository_id
    #|      AND b.branch = m.target_branch
    #|      AND b.workflow_path = c.workflow_path
    #|  ) AS enabled
    #|FROM merge_check c
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|JOIN pipeline_current_run p ON p.repository_id = m.repository_id
    #|  AND p.number = c.run_number
    #|  AND p.merge_check_id = c.id
    #|WHERE c.id = $1
    #|  AND m.repository_id = $2
  tx.query_opt(sql, params=[check_id, repository_id.0]).map(decode_check_rerun)
}
