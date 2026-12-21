///|
pub async fn request_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> Int32 {
  tx.execute(
    "UPDATE merge_request SET comparison_requested = comparison_requested + 1, comparison_poll_after = 0 WHERE repository_id = $1 AND status = 'open' AND (source_branch = $2 OR target_branch = $3)",
    params=[repository_id.0, branch, branch],
  )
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
  tx.execute(
    "INSERT INTO merge_comparison_ref_intent VALUES ($1, $2, $3, $4, $5) ON CONFLICT DO NOTHING",
    params=[repository_id.0, key, reference, old_sha, new_sha],
  )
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
  tx.execute(
    "DELETE FROM merge_comparison_ref_intent WHERE repository_id = $1 AND source_key = $2 AND reference = $3 AND old_sha = $4 AND new_sha = $5",
    params=[repository_id.0, key, reference, old_sha, new_sha],
  )
}

///|
pub async fn pending_comparisons(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  client
  .query_opt(
    "SELECT 1 AS pending FROM merge_comparison_ref_intent WHERE repository_id = $1 LIMIT 1",
    params=[repository_id.0],
  )
  .map(_ => ())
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
  tx
  .query_all(
    "SELECT DISTINCT reference FROM merge_comparison_ref_intent WHERE repository_id = $1",
    params=[repository_id.0],
  )
  .map(row => Comparison::{ reference: row.get_name("reference"), })
}

///|
pub async fn clear_comparisons(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Int32 {
  tx.execute(
    "DELETE FROM merge_comparison_ref_intent WHERE repository_id = $1",
    params=[repository_id.0],
  )
}
