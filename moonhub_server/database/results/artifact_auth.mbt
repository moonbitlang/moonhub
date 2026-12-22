///|
pub async fn remaining_grants(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  now : Int64,
) -> Int32 {
  let delete_pipeline_artifact_runtime_sql =
    // language = SQL
    #|DELETE FROM pipeline_artifact_runtime
    #|WHERE attempt_id = $1
    #|  AND expires_ms <= $2
  let select_pipeline_artifact_runtime_sql =
    // language = SQL
    #|SELECT token_hash
    #|FROM pipeline_artifact_runtime
    #|WHERE attempt_id = $1
  ignore(tx.execute(delete_pipeline_artifact_runtime_sql, params=[id.0, now]))
  tx.query_all(select_pipeline_artifact_runtime_sql, params=[id.0]).length()
}

///|
pub async fn grant_runtime(
  tx : @database.DbTransaction,
  hash : String,
  id : @ids.AttemptId,
  execution : String,
  origin : String,
  expires : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_runtime (token_hash, attempt_id, execution_id, origin, expires_ms)
    #|VALUES ($1, $2, $3, $4, $5)
  ignore(tx.execute(sql, params=[hash, id.0, execution, origin, expires]))
}

///|
pub async fn active_capability_count(
  tx : @database.DbTransaction,
  attempt : @ids.AttemptId,
  now : Int64,
) -> Int64 {
  let delete_pipeline_artifact_capability_sql =
    // language = SQL
    #|DELETE FROM pipeline_artifact_capability
    #|WHERE expires_ms <= $1
  let select_pipeline_artifact_capability_sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM pipeline_artifact_capability c
    #|JOIN pipeline_artifact_runtime r ON r.token_hash = c.runtime_hash
    #|WHERE r.attempt_id = $1
  ignore(tx.execute(delete_pipeline_artifact_capability_sql, params=[now]))
  tx
  .query_one(select_pipeline_artifact_capability_sql, params=[attempt.0])
  .get_name("count")
}

///|
pub async fn grant_capability(
  tx : @database.DbTransaction,
  hash : String,
  runtime_hash : String,
  artifact_id : Int64,
  operation : String,
  now : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_artifact_capability (token_hash, runtime_hash, artifact_id, operation, expires_ms)
    #|VALUES ($1, $2, $3, $4, $5)
  ignore(
    tx.execute(sql, params=[
      hash,
      runtime_hash,
      artifact_id,
      operation,
      now + 600000L,
    ]),
  )
}
