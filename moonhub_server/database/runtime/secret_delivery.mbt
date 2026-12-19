///|
pub async fn mask_oidc_credential(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  hash : String,
  credential : String,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?)",
      params=[id, "@oidc", hash, credential],
    ),
  )
}

///|
pub async fn mask_oidc_token(
  client : @database.DbClient,
  id : @ids.AttemptId,
  hash : String,
  jwt : String,
) -> Unit {
  ignore(
    client.execute(
      "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?)",
      params=[id, "@oidc", hash, jwt],
    ),
  )
}

///|
pub async fn mask_api_download(
  tx : @database.DbTransaction,
  attempt : @ids.AttemptId,
  hash : String,
  capability : String,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO pipeline_secret_delivery(attempt_id,step_id,env_name,value) VALUES(?,?,?,?) ON CONFLICT DO NOTHING",
      params=[attempt, "@artifact-api", hash, capability],
    ),
  )
}
