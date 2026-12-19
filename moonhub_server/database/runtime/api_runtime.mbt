///|
pub async fn api_grant_count(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> Int64 {
  tx
  .query_one("SELECT count(*) n FROM pipeline_api_runtime WHERE attempt_id=?", params=[
    id,
  ])
  .get_name("n")
}

///|
pub async fn insert_api_grant(
  tx : @database.DbTransaction,
  digest : String,
  id : @ids.AttemptId,
  execution_id : String,
  deadline_ms : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_api_runtime(token_hash,attempt_id,execution_id,expires_ms) VALUES(?,?,?,?)",
    params=[digest, id, execution_id, deadline_ms],
  )
}

///|
pub async fn deliver_api_token(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  key : String,
  digest : String,
  credential : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?)",
    params=[id, key, digest, credential],
  )
}

///|
pub struct ApiGrant {
  attempt_id : @ids.AttemptId
  execution_id : String
}

///|
fn decode_api_grant(row : @database.DbRow) -> ApiGrant raise {
  {
    attempt_id: row.get_name("attempt_id"),
    execution_id: row.get_name("execution_id"),
  }
}

///|
pub async fn api_grant(
  tx : @database.DbReadSnapshot,
  digest : String,
  now : Int64,
) -> ApiGrant? {
  tx
  .query_opt(
    "SELECT * FROM pipeline_api_runtime WHERE token_hash=? AND expires_ms>?",
    params=[digest, now],
  )
  .map(decode_api_grant)
}

///|
pub struct ApiRun {
  context : @workflow.RunContext
  merge_check_id : Int64?
}

///|
fn decode_api_run(row : @database.DbRow) -> ApiRun raise {
  {
    context: @workflow.parse_run_context(
      (row.get_name("context_json") : String?).unwrap_or("{}"),
    ),
    merge_check_id: row.get_name("merge_check_id"),
  }
}

///|
pub async fn api_run(
  tx : @database.DbReadSnapshot,
  run_id : @ids.RunId,
) -> ApiRun {
  decode_api_run(
    tx.query_one(
      "SELECT merge_check_id,context_json FROM pipeline_current_run WHERE id=?",
      params=[run_id],
    ),
  )
}

///|
pub async fn api_actor(
  tx : @database.DbReadSnapshot,
  requested_by_user_id : @ids.UserId,
) -> String {
  tx
  .query_one("SELECT name_key FROM \"user\" WHERE id=? AND status='active'", params=[
    requested_by_user_id,
  ])
  .get_name("name_key")
}
