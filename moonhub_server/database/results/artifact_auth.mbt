///|
pub async fn remaining_grants(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  now : Int64,
) -> Int32 {
  ignore(
    tx.execute(
      "DELETE FROM pipeline_artifact_runtime WHERE attempt_id=? AND expires_ms<=?",
      params=[id, now],
    ),
  )
  tx
  .query_all(
    "SELECT token_hash FROM pipeline_artifact_runtime WHERE attempt_id=?",
    params=[id],
  )
  .length()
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
  ignore(
    tx.execute(
      "INSERT INTO pipeline_artifact_runtime(token_hash,attempt_id,execution_id,origin,expires_ms) VALUES(?,?,?,?,?)",
      params=[hash, id, execution, origin, expires],
    ),
  )
}

///|
pub async fn active_capability_count(
  tx : @database.DbTransaction,
  attempt : @ids.AttemptId,
  now : Int64,
) -> Int64 {
  ignore(
    tx.execute("DELETE FROM pipeline_artifact_capability WHERE expires_ms<=?", params=[
      now,
    ]),
  )
  tx
  .query_one(
    "SELECT COUNT(*) AS count FROM pipeline_artifact_capability c JOIN pipeline_artifact_runtime r ON r.token_hash=c.runtime_hash WHERE r.attempt_id=?",
    params=[attempt],
  )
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
  ignore(
    tx.execute(
      "INSERT INTO pipeline_artifact_capability(token_hash,runtime_hash,artifact_id,operation,expires_ms) VALUES(?,?,?,?,?)",
      params=[hash, runtime_hash, artifact_id, operation, now + 600000L],
    ),
  )
}
