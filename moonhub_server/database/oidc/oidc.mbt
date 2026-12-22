///|
pub async fn grant_count(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_oidc_runtime
    #|WHERE attempt_id = $1
  tx.query_one(sql, params=[id.0]).get_name("count")
}

///|
pub async fn insert_grant(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  hash : String,
  execution : String,
  expires : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_oidc_runtime (token_hash, attempt_id, execution_id, expires_ms)
    #|VALUES ($1, $2, $3, $4)
  ignore(tx.execute(sql, params=[hash, id.0, execution, expires]))
}

///|
pub async fn grant_execution(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  hash : String,
  now : Int64,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_oidc_runtime
    #|WHERE token_hash = $1
    #|  AND attempt_id = $2
    #|  AND expires_ms > $3
  let grant = tx.query_opt(sql, params=[hash, id.0, now])
  guard grant is Some(grant) else { return None }
  Some(grant.get_name("execution_id"))
}

///|
pub async fn request_count(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COALESCE(SUM(requests)::bigint, 0) AS count
    #|FROM pipeline_oidc_runtime
    #|WHERE attempt_id = $1
  tx.query_one(sql, params=[id.0]).get_name("count")
}

///|
pub async fn consume_request(
  tx : @database.DbTransaction,
  hash : String,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE pipeline_oidc_runtime
    #|SET requests = requests + 1
    #|WHERE token_hash = $1
  ignore(tx.execute(sql, params=[hash]))
}

///|
pub struct ClaimSource {
  context : @workflow.RunContext
  mr_number : Int64?
  source_branch : String
  public_run_id : Int64?
  run_attempt : Int64
  workflow_path : String
}

///|
pub async fn claim_source(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> ClaimSource {
  let sql =
    // language = SQL
    #|SELECT r.*, m.number AS mr_number
    #|FROM pipeline_current_run r
    #|LEFT JOIN merge_check c ON c.id = r.merge_check_id
    #|LEFT JOIN merge_request m ON m.id = c.merge_request_id
    #|WHERE r.id = $1
  let run = tx.query_one(sql, params=[run_id.0])
  let context : @workflow.RunContext = @workflow.parse_run_context(
    (run.get_name("context_json") : String?).unwrap_or("{}"),
  )
  {
    context,
    mr_number: run.get_name("mr_number"),
    source_branch: run.get_name("source_branch"),
    public_run_id: run.get_name("public_run_id"),
    run_attempt: run.get_name("run_attempt"),
    workflow_path: run.get_name("workflow_path"),
  }
}

///|
pub async fn expire_runtime(client : @database.Database, now : Int64) -> Unit {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_oidc_runtime
    #|WHERE expires_ms <= $1
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_job_attempt a
    #|    WHERE a.id = pipeline_oidc_runtime.attempt_id
    #|      AND a.status IN ('leased', 'running')
    #|  )
  ignore(client.execute(sql, params=[now]))
}
