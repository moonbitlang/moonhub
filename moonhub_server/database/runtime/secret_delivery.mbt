///|
pub async fn mask_oidc_credential(
  tx : @database.DbTransaction,
  id : @ids.AttemptId,
  hash : String,
  credential : String,
) -> Unit {
  ignore(
    tx.execute(insert_pipeline_secret_delivery_sql, params=[
      id.0,
      "@oidc",
      hash,
      credential,
    ]),
  )
}

///|
pub async fn mask_oidc_token(
  client : @database.Database,
  id : @ids.AttemptId,
  hash : String,
  jwt : String,
) -> Unit {
  ignore(
    client.execute(insert_pipeline_secret_delivery_sql, params=[
      id.0,
      "@oidc",
      hash,
      jwt,
    ]),
  )
}

///|
pub async fn mask_api_download(
  tx : @database.DbTransaction,
  attempt : @ids.AttemptId,
  hash : String,
  capability : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_secret_delivery (attempt_id, step_id, env_name, value)
    #|VALUES ($1, $2, $3, $4)
    #|ON CONFLICT DO NOTHING
  ignore(tx.execute(sql, params=[attempt.0, "@artifact-api", hash, capability]))
}
