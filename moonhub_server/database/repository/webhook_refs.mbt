///|
pub async fn prepare_webhook(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  actor_id : @domain.UserId?,
  deploy_key_id : Int64?,
  source_key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO webhook_ref_intent (
    #|  repository_id,
    #|  actor_id,
    #|  deploy_key_id,
    #|  source_key,
    #|  reference,
    #|  old_sha,
    #|  new_sha,
    #|  state
    #|)
    #|SELECT $1, $2, $3, $4, $5, $6, $7, 'prepared'
    #|WHERE EXISTS (
    #|  SELECT 1
    #|  FROM repository_webhook
    #|  WHERE repository_id = $8
    #|    AND active = TRUE
    #|    AND strpos(',' || events || ',', ',push,') > 0
    #|) OR EXISTS (
    #|  SELECT 1
    #|  FROM organization_webhook oh
    #|  JOIN namespace n ON n.organization_id = oh.organization_id
    #|  JOIN repository r ON r.namespace_id = n.id
    #|  WHERE r.id = $9
    #|    AND oh.active = TRUE
    #|    AND strpos(',' || oh.events || ',', ',push,') > 0
    #|)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[
    repository_id.0,
    actor_id.map(id => id.0),
    deploy_key_id,
    source_key,
    reference,
    old_sha,
    new_sha,
    repository_id.0,
    repository_id.0,
  ])
}

///|
pub async fn finish_webhook(
  tx : @database.DbTransaction,
  state : String,
  repository_id : @domain.RepositoryId,
  source_key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE webhook_ref_intent
    #|SET state = $1
    #|WHERE repository_id = $2
    #|  AND source_key = $3
    #|  AND reference = $4
    #|  AND old_sha = $5
    #|  AND new_sha = $6
    #|  AND state = 'prepared'
  tx.execute(sql, params=[
    state,
    repository_id.0,
    source_key,
    reference,
    old_sha,
    new_sha,
  ])
}

///|
pub async fn webhook_refs(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RefIntent] {
  let sql =
    // language = SQL
    #|SELECT id, reference, old_sha, new_sha
    #|FROM webhook_ref_intent
    #|WHERE repository_id = $1
    #|  AND state = 'prepared'
    #|ORDER BY id
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => RefIntent::{
    id: row.get_name("id"),
    reference: row.get_name("reference"),
    old_sha: row.get_name("old_sha"),
    new_sha: row.get_name("new_sha"),
  })
}

///|
pub async fn recover_webhook(
  client : @database.Database,
  state : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE webhook_ref_intent
    #|SET state = $1
    #|WHERE id = $2
    #|  AND state = 'prepared'
  client.execute(sql, params=[state, id])
}

///|
pub async fn deploy_key(
  tx : @database.DbTransaction,
  key_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_deploy_key
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND write_access = TRUE
    #|  AND revoked_at IS NULL
  tx.query_opt(sql, params=[key_id, repository_id.0]).map(_ => ())
}
