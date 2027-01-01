///|
pub async fn api_grant_count(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM pipeline_api_runtime
    #|WHERE attempt_id = $1
  tx.query_one(sql, params=[id.0]).get_name("n")
}

///|
pub async fn insert_api_grant(
  tx : @database.DbTransaction,
  digest : String,
  id : @ids.AttemptId,
  execution_id : String,
  deadline_ms : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_api_runtime (token_hash, attempt_id, execution_id, expires_ms)
    #|VALUES ($1, $2, $3, $4)
  tx.execute(sql, params=[digest, id.0, execution_id, deadline_ms])
}

///|
let insert_pipeline_secret_delivery_sql : String =
  // language = SQL
  #|INSERT INTO pipeline_secret_delivery (attempt_id, step_id, env_name, value)
  #|VALUES ($1, $2, $3, $4)

///|
pub async fn deliver_api_token(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  key : String,
  digest : String,
  credential : String,
) -> Int32 {
  tx.execute(insert_pipeline_secret_delivery_sql, params=[
    id.0,
    key,
    digest,
    credential,
  ])
}

///|
pub struct ApiGrant {
  attempt_id : @ids.AttemptId
  execution_id : String
}

///|
fn decode_api_grant(row : @pgclient.Row) -> ApiGrant raise {
  {
    attempt_id: @ids.Id::new(row.get_name("attempt_id")),
    execution_id: row.get_name("execution_id"),
  }
}

///|
pub async fn api_grant(
  tx : @database.DbReadSnapshot,
  digest : String,
  now : Int64,
) -> ApiGrant? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_api_runtime
    #|WHERE token_hash = $1
    #|  AND expires_ms > $2
  tx.query_opt(sql, params=[digest, now]).map(decode_api_grant)
}

///|
pub struct ApiRun {
  context : @workflow.RunContext
  merge_check_id : Int64?
  untrusted_fork : Bool
}

///|
fn decode_api_run(row : @pgclient.Row) -> ApiRun raise {
  {
    context: @workflow.parse_run_context(
      (row.get_name("context_json") : String?).unwrap_or("{}"),
    ),
    merge_check_id: row.get_name("merge_check_id"),
    untrusted_fork: row.get_name("untrusted_fork"),
  }
}

///|
let select_run_context_sql : String =
  // language = SQL
  #|SELECT merge_check_id, context_json, untrusted_fork
  #|FROM pipeline_run
  #|WHERE id = $1

///|
pub async fn api_run(
  tx : @database.DbReadSnapshot,
  run_id : @ids.RunId,
) -> ApiRun {
  decode_api_run(tx.query_one(select_run_context_sql, params=[run_id.0]))
}

///|
pub async fn api_actor(
  tx : @database.DbReadSnapshot,
  requested_by_user_id : @ids.UserId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT name_key
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active'
  tx.query_one(sql, params=[requested_by_user_id.0]).get_name("name_key")
}
