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
fn decode_check(row : @database.DbRow) -> Check raise {
  {
    workflow_path: row.get_name("workflow_path"),
    automatic: row.get_name("automatic"),
    state: row.get_name("state"),
    conclusion: row.get_name("conclusion"),
    run_number: row.get_name("run_number"),
    last_error: row.get_name("last_error"),
  }
}

///|
pub async fn merge_checks(
  client : @database.DbClient,
  merge_id : Int64,
  version : Int64,
) -> Array[Check] {
  client
  .query_all(
    "SELECT c.* FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id WHERE c.merge_request_id = ? AND c.version = ? AND c.generation = CASE WHEN c.version = m.current_version THEN m.check_generation ELSE (SELECT MAX(n.generation) FROM merge_check n WHERE n.merge_request_id = c.merge_request_id AND n.version = c.version) END ORDER BY c.workflow_path",
    params=[merge_id, version],
  )
  .map(decode_check)
}

///|
pub struct RefActor {
  actor_id : @domain.UserId
}

///|
fn decode_refactor(row : @database.DbRow) -> RefActor raise {
  { actor_id: row.get_name("actor_id"), }
}

///|
pub async fn ref_actor(
  tx : @database.DbTransaction,
  team_id : Int64,
  repository_id : @domain.RepositoryId,
  reference : String,
  source_sha : String,
) -> RefActor? {
  tx
  .query_opt(
    "SELECT e.actor_id FROM repository_ref_event e JOIN \"user\" u ON u.id = e.actor_id LEFT JOIN team_member tm ON tm.user_id = u.id AND tm.team_id = ? WHERE e.repository_id = ? AND e.reference = ? AND e.new_sha = ? AND e.state IN ('ready', 'processed') AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin')) ORDER BY e.id DESC LIMIT 1",
    params=[team_id, repository_id, reference, source_sha],
  )
  .map(decode_refactor)
}

///|
pub async fn check_generation(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int64 {
  tx
  .query_one("SELECT check_generation FROM merge_request WHERE id = ?", params=[
    merge_id,
  ])
  .get_name("check_generation")
}

///|
pub async fn approve_execution(
  tx : @database.DbTransaction,
  merge_id : Int64,
  generation : Int64,
  source_sha : String,
  approved_by : @domain.UserId,
) -> Int32 {
  tx.execute(
    "INSERT INTO merge_execution_approval (merge_request_id, generation, source_sha, user_id) VALUES (?, ?, ?, ?) ON CONFLICT DO NOTHING",
    params=[merge_id, generation, source_sha, approved_by],
  )
}

///|
pub struct Approval {
  requested_by_user_id : @domain.UserId
}

///|
fn decode_approval(row : @database.DbRow) -> Approval raise {
  { requested_by_user_id: row.get_name("requested_by_user_id"), }
}

///|
pub async fn approved_execution(
  tx : @database.DbTransaction,
  team_id : Int64,
  merge_id : Int64,
  generation : Int64,
  source_sha : String,
) -> Approval? {
  tx
  .query_opt(
    "SELECT a.user_id AS requested_by_user_id FROM merge_execution_approval a JOIN \"user\" u ON u.id = a.user_id LEFT JOIN team_member tm ON tm.user_id = u.id AND tm.team_id = ? WHERE a.merge_request_id = ? AND a.generation = ? AND a.source_sha = ? AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin')) ORDER BY a.user_id LIMIT 1",
    params=[team_id, merge_id, generation, source_sha],
  )
  .map(decode_approval)
}

///|
pub struct Workflow {
  workflow_path : String
}

///|
fn decode_workflow(row : @database.DbRow) -> Workflow raise {
  { workflow_path: row.get_name("workflow_path"), }
}

///|
pub async fn required_paths(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Array[Workflow] {
  tx
  .query_all(
    "SELECT workflow_path FROM branch_required_check WHERE repository_id = ? AND branch = ?",
    params=[repository_id, target],
  )
  .map(decode_workflow)
}

///|
pub async fn check_paths(
  tx : @database.DbTransaction,
  merge_id : Int64,
  version : Int64,
  generation : Int64,
) -> Array[Workflow] {
  tx
  .query_all(
    "SELECT workflow_path FROM merge_check WHERE merge_request_id = ? AND version = ? AND generation = ?",
    params=[merge_id, version, generation],
  )
  .map(decode_workflow)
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
  tx.execute(
    "INSERT INTO merge_check (merge_request_id, version, generation, workflow_path, automatic) VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING",
    params=[merge_id, version, generation, path, automatic],
  )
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
  tx.execute(
    "UPDATE merge_check SET requested_by_user_id = ?, state = 'pending', last_error = '', retry_after = 0 WHERE merge_request_id = ? AND version = ? AND generation = ? AND workflow_path = ? AND (state = 'awaiting_approval' OR (state = 'error' AND ?))",
    params=[approved_by, merge_id, version, generation, path, explicit],
  )
}

///|
pub async fn poll_checks(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Int32 {
  tx.execute("UPDATE merge_request SET checks_poll_after = 0 WHERE id = ?", params=[
    merge_id,
  ])
}

///|
pub async fn find_version(
  client : @database.DbClient,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM merge_request WHERE id = ? AND repository_id = ? AND current_version = ?",
    params=[merge_id, repository_id, version],
  )
  .map(_ => ())
}

///|
pub struct Incomplete {
  workflow_path : String
  state : String
}

///|
fn decode_incomplete(row : @database.DbRow) -> Incomplete raise {
  {
    workflow_path: row.get_name("workflow_path"),
    state: row.get_name("state"),
  }
}

///|
pub async fn incomplete_check(
  client : @database.DbClient,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
  target : String,
) -> Incomplete? {
  client
  .query_opt(
    "SELECT b.workflow_path, COALESCE(c.state, '') AS state FROM branch_required_check b JOIN merge_request m ON m.id = ? LEFT JOIN merge_check c ON c.merge_request_id = m.id AND c.version = m.current_version AND c.generation = m.check_generation AND c.workflow_path = b.workflow_path WHERE b.repository_id = ? AND b.branch = ? AND b.whole_workflow = 1 AND (c.id IS NULL OR c.state <> 'completed' OR (c.conclusion <> 'success' AND NOT (c.conclusion = 'skipped' AND c.run_number IS NULL AND EXISTS (SELECT 1 FROM branch_rule bq WHERE bq.repository_id = b.repository_id AND bq.branch = b.branch AND bq.merge_queue = 1)))) ORDER BY CASE WHEN c.state IN ('awaiting_approval', 'completed', 'error') THEN 0 ELSE 1 END, b.workflow_path LIMIT 1",
    params=[merge_id, repository_id, target],
  )
  .map(decode_incomplete)
}

///|
pub async fn queue_merge_check(
  tx : @database.DbTransaction,
  number : @ids.RunNumber,
  actor_id : @domain.UserId,
  merge_check_id : @ids.MergeCheckId,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE merge_check SET run_number = ?, requested_by_user_id = ?, state = 'queued', conclusion = '', last_error = '' WHERE id = ?",
      params=[number, actor_id, merge_check_id],
    ),
  )
}

///|
pub async fn retire_check(tx : @database.DbTransaction, id : Int64) -> Int32 {
  tx.execute(
    "UPDATE merge_check SET state = 'completed', conclusion = 'cancelled' WHERE id = ? AND state IN ('pending', 'awaiting_approval', 'error')",
    params=[id],
  )
}

///|
pub async fn skip_queue_check(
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
