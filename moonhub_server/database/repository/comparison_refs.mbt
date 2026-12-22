///|
pub async fn request_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  // language = SQL
  let sql =
    #|UPDATE merge_request
    #|SET comparison_requested = comparison_requested + 1,
    #|  comparison_poll_after = 0
    #|WHERE repository_id = $1
    #|  AND status = 'open'
    #|  AND (source_branch = $2 OR target_branch = $3)
  tx.execute(sql, params=[repository_id.0, branch, branch])
}

///|
pub async fn prepare_comparison(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  // language = SQL
  let sql =
    #|INSERT INTO merge_comparison_ref_intent
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[repository_id.0, key, reference, old_sha, new_sha])
}

///|
pub async fn finish_comparison(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  key : String,
  reference : String,
  old_sha : String,
  new_sha : String,
) -> Int32 {
  // language = SQL
  let sql =
    #|DELETE FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
    #|  AND source_key = $2
    #|  AND reference = $3
    #|  AND old_sha = $4
    #|  AND new_sha = $5
  tx.execute(sql, params=[repository_id.0, key, reference, old_sha, new_sha])
}

///|
pub async fn pending_comparisons(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  // language = SQL
  let sql =
    #|SELECT 1 AS pending
    #|FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
    #|LIMIT 1
  client.query_opt(sql, params=[repository_id.0]).map(_ => ())
}

///|
pub struct Comparison {
  reference : String
}

///|
pub async fn list_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Array[Comparison] {
  // language = SQL
  let sql =
    #|SELECT DISTINCT reference
    #|FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
  tx
  .query_all(sql, params=[repository_id.0])
  .map(row => Comparison::{ reference: row.get_name("reference"), })
}

///|
pub async fn clear_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  // language = SQL
  let sql =
    #|DELETE FROM merge_comparison_ref_intent
    #|WHERE repository_id = $1
  tx.execute(sql, params=[repository_id.0])
}
