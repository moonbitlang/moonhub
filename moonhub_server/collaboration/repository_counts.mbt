///|
pub async fn repository_open_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> (Int64, Int64) {
  pool.with_client(client => {
    let row = client.query_one(
      (
        #|SELECT
        #|  (SELECT COUNT(*) FROM issue WHERE repository_id = ?1 AND status = 'open') AS issues,
        #|  (SELECT COUNT(*) FROM merge_request WHERE repository_id = ?1 AND status = 'open') AS pull_requests
      ),
      params=[scope.id],
    )
    (row.get_name("issues"), row.get_name("pull_requests"))
  })
}
