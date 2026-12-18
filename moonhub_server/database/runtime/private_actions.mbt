///|
pub async fn private_dependency(
  tx : @database.DbTransaction,
  repository_id : @ids.RepositoryId,
  target : String,
) -> Unit? {
  tx
  .query_opt(
    "SELECT id FROM pipeline_dependency_grant WHERE repository_id=? AND kind='github' AND target=?",
    params=[repository_id, target],
  )
  .map(_ => ())
}
