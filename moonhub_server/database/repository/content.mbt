///|
pub async fn find_merge_revision(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  value : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM merge_request AS mr
    #|JOIN merge_revision AS rev ON rev.merge_request_id = mr.id
    #|WHERE mr.repository_id = $1
    #|  AND (rev.source_sha = $2 OR rev.target_sha = $3)
    #|LIMIT 1
  client.query_opt(sql, params=[repository_id.0, value, value]).map(_ => ())
}
