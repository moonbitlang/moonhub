///|
pub struct Check {
  workflow_path : String
  automatic : Bool
  state : String
  conclusion : String
  run_number : @ids.RunNumber?
  last_error : String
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
  }
}

///|
pub async fn merge_checks(
  client : @database.Database,
  merge_id : Int64,
  version : Int64,
) -> Array[Check] {
  let sql =
    // language = SQL
    #|SELECT c.*
    #|FROM merge_check c
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|WHERE c.merge_request_id = $1
    #|  AND c.version = $2
    #|  AND c.generation = CASE
    #|    WHEN c.version = m.current_version THEN m.check_generation
    #|    ELSE (
    #|      SELECT MAX(n.generation)
    #|      FROM merge_check n
    #|      WHERE n.merge_request_id = c.merge_request_id
    #|        AND n.version = c.version
    #|    )
    #|  END
    #|ORDER BY c.workflow_path
  client.query_all(sql, params=[merge_id, version]).map(decode_check)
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
  reference : String,
  source_sha : String,
) -> RefActor? {
  let sql =
    // language = SQL
    #|SELECT e.actor_id
    #|FROM repository_ref_event e
    #|JOIN "user" u ON u.id = e.actor_id
    #|LEFT JOIN team_member tm ON tm.user_id = u.id
    #|  AND tm.team_id = $1
    #|WHERE e.repository_id = $2
    #|  AND e.reference = $3
    #|  AND e.new_sha = $4
    #|  AND e.state IN ('ready', 'processed')
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin'))
    #|ORDER BY e.id DESC
    #|LIMIT 1
  tx
  .query_opt(sql, params=[team_id, repository_id.0, reference, source_sha])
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
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_execution_approval (merge_request_id, generation, source_sha, user_id)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[merge_id, generation, source_sha, approved_by.0])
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
pub async fn approved_execution(
  tx : @database.DbTransaction,
  team_id : Int64,
  merge_id : Int64,
  generation : Int64,
  source_sha : String,
) -> Approval? {
  let sql =
    // language = SQL
    #|SELECT a.user_id AS requested_by_user_id
    #|FROM merge_execution_approval a
    #|JOIN "user" u ON u.id = a.user_id
    #|LEFT JOIN team_member tm ON tm.user_id = u.id
    #|  AND tm.team_id = $1
    #|WHERE a.merge_request_id = $2
    #|  AND a.generation = $3
    #|  AND a.source_sha = $4
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR tm.role IN ('owner', 'admin'))
    #|ORDER BY a.user_id
    #|LIMIT 1
  tx
  .query_opt(sql, params=[team_id, merge_id, generation, source_sha])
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
pub async fn check_paths(
  tx : @database.DbTransaction,
  merge_id : Int64,
  version : Int64,
  generation : Int64,
) -> Array[Workflow] {
  let sql =
    // language = SQL
    #|SELECT workflow_path
    #|FROM merge_check
    #|WHERE merge_request_id = $1
    #|  AND version = $2
    #|  AND generation = $3
  tx.query_all(sql, params=[merge_id, version, generation]).map(decode_workflow)
}

///|
pub async fn insert_check(
  tx : @database.DbTransaction,
  merge_id : Int64,
  version : Int64,
  generation : Int64,
  path : String,
  automatic : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_check (merge_request_id, version, generation, workflow_path, automatic)
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[merge_id, version, generation, path, automatic])
}

///|
pub async fn request_check(
  tx : @database.DbTransaction,
  approved_by : @domain.UserId,
  merge_id : Int64,
  version : Int64,
  generation : Int64,
  path : String,
  explicit : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET requested_by_user_id = $1,
    #|  state = 'pending',
    #|  last_error = '',
    #|  retry_after = 0
    #|WHERE merge_request_id = $2
    #|  AND version = $3
    #|  AND generation = $4
    #|  AND workflow_path = $5
    #|  AND (state = 'awaiting_approval' OR (state = 'error' AND $6))
  tx.execute(sql, params=[
    approved_by.0,
    merge_id,
    version,
    generation,
    path,
    explicit,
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
pub async fn find_version(
  client : @database.Database,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_request
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND current_version = $3
  client
  .query_opt(sql, params=[merge_id, repository_id.0, version])
  .map(_ => ())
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
    #|LEFT JOIN merge_check c ON c.merge_request_id = m.id
    #|  AND c.version = m.current_version
    #|  AND c.generation = m.check_generation
    #|  AND c.workflow_path = b.workflow_path
    #|WHERE b.repository_id = $2
    #|  AND b.branch = $3
    #|  AND b.whole_workflow = TRUE
    #|  AND (
    #|    c.id IS NULL
    #|    OR c.state <> 'completed'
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
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET
    #|  run_number = $1,
    #|  requested_by_user_id = $2,
    #|  state = 'queued',
    #|  conclusion = '',
    #|  last_error = ''
    #|WHERE id = $3
  ignore(tx.execute(sql, params=[number.0, actor_id.0, merge_check_id.0]))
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
    #|WHERE id = $1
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
    #|WHERE id = $2
    #|  AND state = 'pending'
    #|  AND requested_by_user_id = $3
  client.execute(sql, params=[message, check_id, requested_by_user_id])
}
