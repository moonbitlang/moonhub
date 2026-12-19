///|
pub async fn git_token(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
) -> SecretValue? {
  tx
  .query_opt(
    "SELECT value FROM pipeline_secret_delivery WHERE attempt_id=? AND step_id='@source-git' AND env_name='token'",
    params=[id],
  )
  .map(decode_secret_value)
}

///|
pub async fn insert_git_token(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  token : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,'@source-git','token',?)",
    params=[id, token],
  )
}

///|
pub struct SourceRevision {
  source_sha : String
}

///|
fn decode_source_revision(row : @database.DbRow) -> SourceRevision raise {
  { source_sha: row.get_name("source_sha"), }
}

///|
pub async fn source_revision(
  tx : @database.DbReadSnapshot,
  run_id : @ids.RunId,
) -> SourceRevision? {
  tx
  .query_opt(
    "SELECT v.source_sha FROM pipeline_current_run r JOIN merge_check c ON c.id=r.merge_check_id JOIN merge_revision v ON v.merge_request_id=c.merge_request_id AND v.version=c.version WHERE r.id=?",
    params=[run_id],
  )
  .map(decode_source_revision)
}

///|
pub struct GitExecution {
  execution_id : String
}

///|
fn decode_git_execution(row : @database.DbRow) -> GitExecution raise {
  { execution_id: row.get_name("execution_id"), }
}

///|
pub async fn git_execution(
  tx : @database.DbReadSnapshot,
  id : @ids.AttemptId,
  token : String,
) -> GitExecution? {
  tx
  .query_opt(
    "SELECT a.execution_id FROM pipeline_secret_delivery s JOIN pipeline_job_attempt a ON a.id=s.attempt_id WHERE s.attempt_id=? AND s.step_id='@source-git' AND s.env_name='token' AND s.value=?",
    params=[id, token],
  )
  .map(decode_git_execution)
}

///|
pub struct GitContext {
  context : @workflow.RunContext?
}

///|
fn decode_git_context(row : @database.DbRow) -> GitContext raise {
  {
    context: (row.get_name("context_json") : String?).map(
      @workflow.parse_run_context,
    ),
  }
}

///|
pub async fn git_context(
  tx : @database.DbReadSnapshot,
  run_id : @ids.RunId,
) -> GitContext {
  decode_git_context(
    tx.query_one("SELECT context_json FROM pipeline_current_run WHERE id=?", params=[
      run_id,
    ]),
  )
}
