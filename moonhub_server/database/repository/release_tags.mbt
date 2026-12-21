///|
pub async fn published_tag(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  tag : String,
) -> Unit? {
  tx
  .query_opt(
    "SELECT id FROM repository_release WHERE repository_id=$1 AND tag=$2 AND draft=FALSE AND deleted=FALSE",
    params=[repository_id.0, tag],
  )
  .map(_ => ())
}
