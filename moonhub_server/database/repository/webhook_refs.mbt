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
  tx.execute(
    "INSERT INTO webhook_ref_intent(repository_id,actor_id,deploy_key_id,source_key,reference,old_sha,new_sha,state) SELECT ?,?,?,?,?,?,?,'prepared' WHERE EXISTS(SELECT 1 FROM repository_webhook WHERE repository_id=? AND active=1 AND instr(',' || events || ',',',push,')>0) ON CONFLICT DO NOTHING",
    params=[
      repository_id, actor_id, deploy_key_id, source_key, reference, old_sha, new_sha,
      repository_id,
    ],
  )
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
  tx.execute(
    "UPDATE webhook_ref_intent SET state=? WHERE repository_id=? AND source_key=? AND reference=? AND old_sha=? AND new_sha=? AND state='prepared'",
    params=[state, repository_id, source_key, reference, old_sha, new_sha],
  )
}

///|
pub async fn webhook_refs(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Array[RefIntent] {
  client
  .query_all(
    "SELECT id,reference,old_sha,new_sha FROM webhook_ref_intent WHERE repository_id=? AND state='prepared' ORDER BY id",
    params=[repository_id],
  )
  .map(row => RefIntent::{
    id: row.get_name("id"),
    reference: row.get_name("reference"),
    old_sha: row.get_name("old_sha"),
    new_sha: row.get_name("new_sha"),
  })
}

///|
pub async fn recover_webhook(
  client : @database.DbClient,
  state : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE webhook_ref_intent SET state=? WHERE id=? AND state='prepared'",
    params=[state, id],
  )
}

///|
pub async fn deploy_key(
  tx : @database.DbTransaction,
  key_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  tx
  .query_opt(
    "SELECT id FROM repository_deploy_key WHERE id=? AND repository_id=? AND write_access=1 AND revoked_at IS NULL",
    params=[key_id, repository_id],
  )
  .map(_ => ())
}
