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
  #|WHERE m.id = $1 AND c.head_run_id IS NULL
  #|  AND (
  #|    m.status <> 'open'
  #|    OR m.draft = TRUE
  #|    OR NOT c.active
  #|    OR c.generation <> m.check_generation
  #|    OR (
  #|      c.automatic = FALSE AND NOT c.requires_explicit_approval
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
    #|  AND active AND state = 'pending'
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
    #|  AND c.active AND c.head_sha = m.head_sha AND c.target_sha = m.target_sha AND c.target_branch = m.target_branch
    #|  AND c.generation = m.check_generation
    #|  AND c.requested_by_user_id = $2
    #|  AND m.comparison_requested = m.comparison_processed
    #|  AND m.comparison_state = 'current'
  tx.query_opt(sql, params=[check_id, id.0]).map(_ => ())
}

///|
pub async fn defer_check(
  client : @database.Database,
  attempt : CheckClaim,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  checks_poll_after = LEAST(checks_poll_after, floor(extract(epoch FROM clock_timestamp()))::bigint + 1)
    #|WHERE id = $1
    #|  AND head_sha IS NOT DISTINCT FROM $2 AND target_sha IS NOT DISTINCT FROM $6 AND target_branch = $7
    #|  AND check_generation = $3
    #|  AND comparison_requested = $4
    #|  AND checks_poll_after = $5
  client.execute(sql, params=[
    attempt.id,
    attempt.head_sha,
    attempt.check_generation,
    attempt.comparison_requested,
    attempt.checks_poll_after,
    attempt.target_sha,
    attempt.target_branch,
  ])
}

///|
pub async fn finish_check(
  client : @database.Database,
  attempt : CheckClaim,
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
    #|          AND c.active
    #|          AND c.generation = merge_request.check_generation
    #|          AND c.state = 'pending'
    #|      ), floor(extract(epoch FROM clock_timestamp()))::bigint + 60)
    #|    )
    #|  )
    #|WHERE id = $1
    #|  AND head_sha IS NOT DISTINCT FROM $2 AND target_sha IS NOT DISTINCT FROM $6 AND target_branch = $7
    #|  AND check_generation = $3
    #|  AND comparison_requested = $4
    #|  AND checks_poll_after = $5
  client.execute(sql, params=[
    attempt.id,
    attempt.head_sha,
    attempt.check_generation,
    attempt.comparison_requested,
    attempt.checks_poll_after,
    attempt.target_sha,
    attempt.target_branch,
  ])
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
    #|SELECT m.id, m.number, r.id AS repository_id, r.namespace_id AS team_id, r.name,
    #|  n.name_key AS owner
    #|FROM merge_request m
    #|JOIN repository r ON r.id = m.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE r.ready = TRUE
    #|  AND m.checks_poll_after <= floor(extract(epoch FROM clock_timestamp()))::bigint
    #|  AND (
    #|    (m.status = 'open' AND m.draft = FALSE)
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM merge_check c
    #|      WHERE c.merge_request_id = m.id AND c.head_run_id IS NULL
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
  head_sha : String?
  target_sha : String?
  target_branch : String
  check_generation : Int64
  comparison_requested : Int64
  checks_poll_after : Int64
}

///|
fn decode_check_claim(row : @pgclient.Row) -> CheckClaim raise {
  {
    id: row.get_name("id"),
    head_sha: row.get_name("head_sha"),
    target_sha: row.get_name("target_sha"),
    target_branch: row.get_name("target_branch"),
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
    #|RETURNING id, head_sha, target_sha, target_branch, check_generation, comparison_requested, checks_poll_after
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
    #|  AND c.active AND c.head_sha = m.head_sha AND c.target_sha = m.target_sha AND c.target_branch = m.target_branch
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
    #|  c.active AND c.head_sha = m.head_sha AND c.target_sha = m.target_sha AND c.target_branch = m.target_branch
    #|  AND c.generation = m.check_generation AND c.candidate_sha = m.test_merge_sha AS current_check,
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
    #|  AND p.workflow_path = c.workflow_path AND p.commit_sha = c.candidate_sha
    #|WHERE c.id = $1
    #|  AND m.repository_id = $2
  tx.query_opt(sql, params=[check_id, repository_id.0]).map(decode_check_rerun)
}

///|
pub async fn needs_archive(
  client : @database.Database,
  id : Int64,
  generation : Int64,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1 FROM merge_check
    #|WHERE merge_request_id=$1 AND active AND generation=$2 AND candidate_sha IS NULL LIMIT 1
  client.query_opt(sql, params=[id, generation]) is Some(_)
}

///|
// Publication under the repository lock also binds checks waiting for approval.
// A new comparison or a concurrently prepared, different candidate wins.
pub async fn bind_candidate(
  client : @database.Database,
  id : Int64,
  head : String,
  target : String,
  branch : String,
  generation : Int64,
  sha : String,
) -> Bool {
  let sql =
    // language = SQL
    #|WITH current AS (
    #|  UPDATE merge_request SET test_merge_sha = $6
    #|  WHERE id = $1 AND head_sha = $2 AND target_sha = $3 AND target_branch = $4
    #|    AND check_generation = $5 AND status = 'open' AND NOT draft
    #|    AND comparison_state = 'current' AND comparison_requested = comparison_processed
    #|    AND (test_merge_sha IS NULL OR test_merge_sha = $6)
    #|  RETURNING id, merge_base_sha
    #|), bound AS (
    #|  UPDATE merge_check c SET candidate_sha = $6
    #|  FROM current m WHERE c.merge_request_id = m.id AND c.active AND c.generation = $5
    #|    AND c.candidate_sha IS NULL AND c.head_sha=$2 AND c.target_sha=$3
    #|    AND c.target_branch=$4 AND c.merge_base_sha=m.merge_base_sha
    #|)
    #|SELECT id FROM current
  client.query_opt(sql, params=[id, head, target, branch, generation, sha])
  is Some(_)
}

///|
// A loose rule applies only to a push of the exact source ref with the same
// workflow definition. Never replace an attempted test merge, even on failure.
pub async fn link_push_check(
  client : @database.Database,
  check_id : Int64,
  workflow_source : String,
  actor : @ids.UserId,
) -> Bool {
  let sql =
    // language = SQL
    #|UPDATE merge_check c SET head_run_id = r.id, state = 'queued'
    #|FROM merge_request m
    #|JOIN branch_rule b ON b.repository_id = m.repository_id AND b.branch = m.target_branch
    #|JOIN LATERAL (
    #|  SELECT id, new_sha, source_key FROM repository_ref_event
    #|  WHERE repository_id=m.repository_id AND reference='refs/heads/' || m.source_branch
    #|    AND state IN ('ready','processed') ORDER BY id DESC LIMIT 1
    #|) e ON e.new_sha=m.head_sha
    #|JOIN pipeline_current_run r ON r.trigger_event_id = e.id AND r.repository_id = m.repository_id
    #|  AND r.source_branch = m.source_branch AND r.commit_sha = m.head_sha AND r.run_attempt = 1
    #|WHERE c.id = $1 AND c.active AND c.state = 'pending' AND c.run_number IS NULL
    #|  AND c.requested_by_user_id = $3 AND c.merge_request_id = m.id
    #|  AND c.candidate_sha = m.test_merge_sha AND c.generation = m.check_generation
    #|  AND b.check_policy = 'loose' AND r.workflow_path = c.workflow_path AND r.workflow_source = $2
    #|  AND r.merge_check_id IS NULL AND r.merge_group_id IS NULL
    #|  AND NOT EXISTS (SELECT FROM repository_last_push p
    #|    WHERE p.repository_id=m.repository_id AND p.branch=m.source_branch
    #|      AND p.source_key <> e.source_key)
  client.execute(sql, params=[check_id, workflow_source, actor.0]) == 1
}
