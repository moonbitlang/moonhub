///|
pub struct Check {
  workflow_path : String
  automatic : Bool
  state : String
  conclusion : String
  run_number : @ids.RunNumber?
  last_error : String
  candidate_sha : String?
}

///|
fn decode_check(row : @pgclient.Row) -> Check raise {
  {
    workflow_path: row.get_name("workflow_path"),
    automatic: row.get_name("automatic"),
    state: row.get_name("state"),
    conclusion: row.get_name("conclusion"),
    run_number: match (row.get_name("run_number") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    last_error: row.get_name("last_error"),
    candidate_sha: row.get_name("candidate_sha"),
  }
}

///|
pub async fn merge_checks(
  client : @database.Database,
  mr : MergeRequest,
) -> Array[Check] {
  let sql =
    // language = SQL
    #|WITH request AS (
    #|  SELECT id, check_generation, (head_sha=$2 AND target_branch=$3 AND target_sha=$4 AND status='open' AND NOT draft) IS TRUE AS live
    #|  FROM merge_request WHERE id=$1
    #|), selected AS (
    #|  SELECT id FROM merge_check
    #|  WHERE merge_request_id=$1 AND active AND head_sha=$2 AND target_branch=$3 AND target_sha=$4
    #|    AND generation=(SELECT check_generation FROM request WHERE live)
    #|  UNION ALL
    #|  SELECT max(id) FROM merge_check
    #|  WHERE merge_request_id=$1 AND head_sha=$2 AND target_branch=$3 AND target_sha=$4
    #|    AND NOT (SELECT live FROM request)
    #|  GROUP BY workflow_path
    #|)
    #|SELECT c.*
    #|FROM selected s JOIN merge_check_result c ON c.id=s.id
    #|ORDER BY c.workflow_path
  client
  .query_all(sql, params=[mr.id, mr.head_sha, mr.target, mr.target_sha])
  .map(decode_check)
}

///|
pub struct RefActor {
  actor_id : @domain.UserId
}

///|
fn decode_refactor(row : @pgclient.Row) -> RefActor raise {
  { actor_id: @ids.Id::new(row.get_name("actor_id")), }
}

///|
pub async fn ref_actor(
  tx : @database.DbTransaction,
  team_id : Int64,
  repository_id : @domain.RepositoryId,
  branch : String,
  source_sha : String,
) -> RefActor? {
  let sql =
    // language = SQL
    #|SELECT e.actor_id
    #|FROM (
    #|  SELECT actor_id, new_sha, source_key FROM repository_ref_event
    #|  WHERE repository_id=$2 AND reference='refs/heads/' || $3 AND state IN ('ready','processed')
    #|  ORDER BY id DESC LIMIT 1
    #|) e
    #|JOIN "user" u ON u.id = e.actor_id
    #|LEFT JOIN namespace n ON n.id = $1
    #|LEFT JOIN organization_member om ON om.user_id = u.id
    #|  AND om.organization_id = n.organization_id
    #|WHERE e.new_sha = $4
    #|  AND NOT EXISTS (SELECT FROM repository_last_push p
    #|    WHERE p.repository_id=$2 AND p.branch=$3
    #|      AND p.source_key <> e.source_key)
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR (n.kind = 'user' AND n.user_id = u.id) OR om.role IN ('owner', 'admin'))
  tx
  .query_opt(sql, params=[team_id, repository_id.0, branch, source_sha])
  .map(decode_refactor)
}

///|
pub async fn check_generation(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT check_generation
    #|FROM merge_request
    #|WHERE id = $1
  tx.query_one(sql, params=[merge_id]).get_name("check_generation")
}

///|
pub async fn approve_execution(
  tx : @database.DbTransaction,
  merge_id : Int64,
  generation : Int64,
  source_sha : String,
  approved_by : @domain.UserId,
  explicit~ : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_execution_approval (merge_request_id, generation, source_sha, user_id, target_branch)
    #|SELECT m.id, m.check_generation, m.head_sha, $4, m.target_branch
    #|FROM merge_request m WHERE m.id = $1 AND m.check_generation = $2
    #|  AND m.head_sha = $3 AND m.status = 'open' AND NOT m.draft
    #|ON CONFLICT (merge_request_id, generation, source_sha, user_id)
    #|DO UPDATE SET target_branch = EXCLUDED.target_branch
    #|WHERE $5 AND merge_execution_approval.target_branch IS NULL
  tx.execute(sql, params=[
    merge_id,
    generation,
    source_sha,
    approved_by.0,
    explicit,
  ])
}

///|
pub struct Approval {
  requested_by_user_id : @domain.UserId
}

///|
fn decode_approval(row : @pgclient.Row) -> Approval raise {
  { requested_by_user_id: @ids.Id::new(row.get_name("requested_by_user_id")), }
}

///|
fn live_merge_check_coords_sql(
  check_alias : String,
  mr_alias : String,
) -> String {
  let sql =
    // language = SQL
    $|\{check_alias}.active
    $|  AND \{check_alias}.generation = \{mr_alias}.check_generation
    $|  AND \{check_alias}.head_sha = \{mr_alias}.head_sha
    $|  AND \{check_alias}.target_sha = \{mr_alias}.target_sha
    $|  AND \{check_alias}.merge_base_sha = \{mr_alias}.merge_base_sha
    $|  AND \{check_alias}.target_branch = \{mr_alias}.target_branch
  sql
}

///|
let approved_execution_from_sql : String =
  // language = SQL
  #|FROM merge_execution_approval a
  #|JOIN merge_request m ON m.id = a.merge_request_id AND m.target_branch = a.target_branch
  #|  AND m.check_generation = a.generation AND m.head_sha = a.source_sha
  #|JOIN "user" u ON u.id = a.user_id
  #|LEFT JOIN namespace n ON n.id = $1
  #|LEFT JOIN organization_member om ON om.user_id = u.id
  #|  AND om.organization_id = n.organization_id
  #|WHERE a.merge_request_id = $2
  #|  AND a.generation = $3
  #|  AND a.source_sha = $4
  #|  AND u.status = 'active'
  #|  AND (u.is_site_admin = TRUE OR (n.kind = 'user' AND n.user_id = u.id) OR om.role IN ('owner', 'admin'))

///|
pub async fn approved_execution(
  tx : @database.DbTransaction,
  team_id : Int64,
  merge_id : Int64,
  generation : Int64,
  source_sha : String,
  requester : @domain.UserId?,
) -> Approval? {
  let sql =
    // language = SQL
    #|SELECT a.user_id AS requested_by_user_id
    $|\{approved_execution_from_sql}
    #|ORDER BY (a.user_id = $5) DESC, a.user_id
    #|LIMIT 1
  tx
  .query_opt(sql, params=[
    team_id,
    merge_id,
    generation,
    source_sha,
    requester.map(id => id.0),
  ])
  .map(decode_approval)
}

///|
pub struct Workflow {
  workflow_path : String
}

///|
fn decode_workflow(row : @pgclient.Row) -> Workflow raise {
  { workflow_path: row.get_name("workflow_path"), }
}

///|
pub async fn required_paths(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Array[Workflow] {
  let sql =
    // language = SQL
    #|SELECT workflow_path
    #|FROM branch_required_check
    #|WHERE repository_id = $1
    #|  AND branch = $2
  tx.query_all(sql, params=[repository_id.0, target]).map(decode_workflow)
}

///|
// A schema 87 check can still be pending even though its execution grant
// lost its target. Reconcile before the worker reads pending checks, including
// on sites already upgraded. The path set is unchanged by the state update.
pub async fn reconcile_check_paths(
  tx : @database.DbTransaction,
  merge_id : Int64,
  generation : Int64,
) -> Array[Workflow] {
  let sql =
    // language = SQL
    #|WITH reset_pending AS (
    #|  UPDATE merge_check c SET state = 'awaiting_approval', requested_by_user_id = NULL
    #|  FROM merge_execution_approval a
    #|  WHERE c.merge_request_id = $1 AND c.generation = $2 AND c.active
    #|    AND c.state = 'pending' AND c.run_number IS NULL AND c.head_run_id IS NULL
    #|    AND a.merge_request_id = c.merge_request_id AND a.generation = c.generation
    #|    AND a.source_sha = c.head_sha AND a.user_id = c.requested_by_user_id
    #|    AND a.target_branch IS NULL
    #|)
    #|SELECT workflow_path
    #|FROM merge_check
    #|WHERE merge_request_id = $1
    #|  AND active
    #|  AND generation = $2
  tx.query_all(sql, params=[merge_id, generation]).map(decode_workflow)
}

///|
pub async fn insert_check(
  tx : @database.DbTransaction,
  merge_id : Int64,
  generation : Int64,
  path : String,
  automatic : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_check (merge_request_id, generation, workflow_path, automatic)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[merge_id, generation, path, automatic])
}

///|
pub async fn request_check(
  tx : @database.DbTransaction,
  approved_by : @domain.UserId,
  merge_id : Int64,
  generation : Int64,
  path : String,
  explicit : Bool,
  reapprove : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET requested_by_user_id = $1,
    #|  state = 'pending',
    #|  requires_explicit_approval = FALSE,
    #|  last_error = '',
    #|  retry_after = 0
    #|WHERE merge_request_id = $2
    #|  AND active
    #|  AND generation = $3
    #|  AND workflow_path = $4
    #|  AND (NOT requires_explicit_approval OR $6)
    #|  AND (state = 'awaiting_approval' OR (state = 'error' AND $5))
  tx.execute(sql, params=[
    approved_by.0,
    merge_id,
    generation,
    path,
    explicit,
    reapprove,
  ])
}

///|
pub async fn poll_checks(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET checks_poll_after = 0
    #|WHERE id = $1
  tx.execute(sql, params=[merge_id])
}

///|
pub async fn current_check_inputs(
  client : @database.Database,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
  mr : MergeRequest,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT COALESCE(b.check_policy, 'candidate') AS check_policy
    #|FROM merge_request m
    #|LEFT JOIN branch_rule b ON b.repository_id = m.repository_id AND b.branch = m.target_branch
    #|WHERE m.id = $1 AND m.repository_id = $2
    #|  AND m.head_sha = $3 AND m.target_sha = $4 AND m.target_branch = $5
  client
  .query_opt(sql, params=[
    merge_id,
    repository_id.0,
    mr.head_sha,
    mr.target_sha,
    mr.target,
  ])
  .map(row => row.get_name("check_policy"))
}

///|
pub struct Incomplete {
  workflow_path : String
  state : String
}

///|
fn decode_incomplete(row : @pgclient.Row) -> Incomplete raise {
  {
    workflow_path: row.get_name("workflow_path"),
    state: row.get_name("state"),
  }
}

///|
pub async fn incomplete_check(
  client : @database.Database,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Incomplete? {
  let sql =
    // language = SQL
    #|SELECT b.workflow_path, COALESCE(c.state, '') AS state
    #|FROM branch_required_check b
    #|JOIN merge_request m ON m.id = $1
    #|LEFT JOIN merge_check_result c ON c.merge_request_id = m.id
    $|  AND \{live_merge_check_coords_sql("c", "m")}
    #|  AND c.workflow_path = b.workflow_path
    #|WHERE b.repository_id = $2
    #|  AND b.branch = $3
    #|  AND b.whole_workflow = TRUE
    #|  AND (
    #|    c.id IS NULL
    #|    OR c.state <> 'completed'
    #|    OR (c.conclusion = 'success' AND NOT EXISTS (
    #|      SELECT 1 FROM pipeline_current_run r
    #|      WHERE r.repository_id = m.repository_id AND r.number = c.run_number
    #|        AND r.workflow_path = c.workflow_path AND r.commit_sha = c.candidate_sha
    #|        AND ((r.merge_check_id = c.id AND c.candidate_sha = m.test_merge_sha)
    #|          OR (COALESCE(r.public_run_id, r.id) = c.head_run_id AND c.candidate_sha = m.head_sha))
    #|        AND r.status = 'completed' AND r.conclusion = 'success'
    #|    ))
    #|    OR (
    #|      c.conclusion <> 'success'
    #|      AND NOT (
    #|        c.conclusion = 'skipped'
    #|        AND c.run_number IS NULL
    #|        AND EXISTS (
    #|          SELECT 1
    #|          FROM branch_rule bq
    #|          WHERE bq.repository_id = b.repository_id
    #|            AND bq.branch = b.branch
    #|            AND bq.merge_queue = TRUE
    #|        )
    #|      )
    #|    )
    #|  )
    #|ORDER BY CASE
    #|  WHEN c.state IN ('awaiting_approval', 'completed', 'error') THEN 0
    #|  ELSE 1
    #|END, b.workflow_path
    #|LIMIT 1
  client
  .query_opt(sql, params=[merge_id, repository_id.0, target])
  .map(decode_incomplete)
}

///|
pub async fn queue_merge_check(
  tx : @database.DbTransaction,
  number : @ids.RunNumber,
  actor_id : @domain.UserId,
  merge_check_id : @ids.MergeCheckId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET
    #|  run_number = $1,
    #|  requested_by_user_id = $2,
    #|  state = 'queued',
    #|  conclusion = '',
    #|  last_error = '',
    #|  candidate_sha = r.commit_sha
    #|FROM pipeline_current_run r JOIN merge_request m ON m.repository_id = r.repository_id
    #|WHERE merge_check.id = $3 AND merge_check.active AND m.id = merge_check.merge_request_id
    #|  AND r.number = $1 AND r.merge_check_id = $3 AND r.workflow_path = merge_check.workflow_path
    #|  AND r.commit_sha = merge_check.candidate_sha AND r.commit_sha = m.test_merge_sha
  tx.execute(sql, params=[number.0, actor_id.0, merge_check_id.0])
}

///|
pub async fn retire_check(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET state = 'completed',
    #|  conclusion = 'cancelled'
    #|WHERE id = $1
    #|  AND state IN ('pending', 'awaiting_approval', 'error')
  tx.execute(sql, params=[id])
}

///|
pub async fn skip_queue_check(
  client : @database.Database,
  check_id : Int64,
  id : @ids.RepositoryId,
  target : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET state = 'completed',
    #|  conclusion = 'skipped',
    #|  last_error = ''
    #|WHERE id = $1 AND active
    #|  AND state = 'pending'
    #|  AND run_number IS NULL
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM branch_rule
    #|    WHERE repository_id = $2
    #|      AND branch = $3
    #|      AND merge_queue = TRUE
    #|  )
  client.execute(sql, params=[check_id, id.0, target])
}

///|
pub async fn fail_check(
  client : @database.Database,
  message : String,
  check_id : Int64,
  requested_by_user_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET state = 'error',
    #|  last_error = $1
    #|WHERE id = $2 AND active
    #|  AND state = 'pending'
    #|  AND requested_by_user_id = $3
  client.execute(sql, params=[message, check_id, requested_by_user_id])
}
