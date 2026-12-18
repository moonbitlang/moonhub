///|
pub async fn find_merge_revision(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  value : String,
) -> Unit? {
  client
  .query_opt(
    (
      #|SELECT 1
      #|FROM merge_request AS mr
      #|JOIN merge_revision AS rev ON rev.merge_request_id = mr.id
      #|WHERE mr.repository_id = ? AND (rev.source_sha = ? OR rev.target_sha = ?)
      #|LIMIT 1
    ),
    params=[repository_id, value, value],
  )
  .map(_ => ())
}
