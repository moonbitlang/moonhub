///|
pub async fn published_tag(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  tag : String,
) -> Unit? {
  tx
  .query_opt(
    "SELECT id FROM repository_release WHERE repository_id=? AND tag=? AND draft=0 AND deleted=0",
    params=[repository_id, tag],
  )
  .map(_ => ())
}
