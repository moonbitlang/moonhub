///|
pub async fn prepare_mirror_ref(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source_key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO mirror_ref_intent (repository_id, source_key, reference, old_sha, new_sha, state)
    #|SELECT $1, $2, $3, $4, $5, 'prepared'
    #|WHERE EXISTS (
    #|  SELECT 1
    #|  FROM repository_mirror
    #|  WHERE repository_id = $6
    #|    AND active = TRUE
    #|    AND (branch IS NULL OR 'refs/heads/' || branch = $7)
    #|)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[
    repository_id.0,
    source_key,
    reference,
    old_sha,
    new_sha,
    repository_id.0,
    reference,
  ])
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
  let sql =
    // language = SQL
    #|UPDATE mirror_ref_intent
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
pub struct RefIntent {
  id : Int64
  reference : String
  old_sha : String
  new_sha : String
}

///|
pub async fn mirror_refs(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RefIntent] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM mirror_ref_intent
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
pub async fn recover_mirror_ref(
  client : @database.Database,
  state : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE mirror_ref_intent
    #|SET state = $1
    #|WHERE id = $2
    #|  AND state = 'prepared'
  client.execute(sql, params=[state, id])
}

///|
pub async fn cleanup_mirror_refs(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM mirror_ref_intent
    #|WHERE repository_id = $1
    #|  AND state <> 'prepared'
  client.execute(sql, params=[repository_id.0])
}
