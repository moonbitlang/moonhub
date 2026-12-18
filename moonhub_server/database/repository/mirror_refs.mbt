///|
pub async fn prepare_mirror_ref(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source_key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO mirror_ref_intent(repository_id,source_key,reference,old_sha,new_sha,state) SELECT ?,?,?,?,?,'prepared' WHERE EXISTS(SELECT 1 FROM repository_mirror WHERE repository_id=? AND active=1 AND (branch IS NULL OR 'refs/heads/' || branch=?)) ON CONFLICT DO NOTHING",
    params=[
      repository_id, source_key, reference, old_sha, new_sha, repository_id, reference,
    ],
  )
}

///|
pub async fn finish_mirror_ref(
  tx : @database.DbTransaction,
  state : String,
  repository_id : @domain.RepositoryId,
  source_key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  tx.execute(
    "UPDATE mirror_ref_intent SET state=? WHERE repository_id=? AND source_key=? AND reference=? AND old_sha=? AND new_sha=? AND state='prepared'",
    params=[state, repository_id, source_key, reference, old_sha, new_sha],
  )
}

///|
pub struct RefIntent {
  id : Int64
  reference : String
  old_sha : String
  new_sha : String
}

///|
pub async fn mirror_refs(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Array[RefIntent] {
  client
  .query_all(
    "SELECT * FROM mirror_ref_intent WHERE repository_id=? AND state='prepared' ORDER BY id",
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
pub async fn recover_mirror_ref(
  client : @database.DbClient,
  state : String,
  id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE mirror_ref_intent SET state=? WHERE id=? AND state='prepared'",
    params=[state, id],
  )
}

///|
pub async fn cleanup_mirror_refs(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  client.execute(
    "DELETE FROM mirror_ref_intent WHERE repository_id=? AND state<>'prepared'",
    params=[repository_id],
  )
}
