///|
pub async fn active_run_counts(
  tx : @database.DbTransaction,
  repository_id : @ids.RepositoryId,
  actor_id : @ids.UserId,
) -> (Int64, Int64) {
  let sql =
    // language = SQL
    #|SELECT
    #|  (SELECT COUNT(*) FROM pipeline_run
    #|   WHERE repository_id = $1 AND status IN ('queued', 'running')) AS repo_active,
    #|  (SELECT COUNT(*) FROM pipeline_run
    #|   WHERE requested_by_user_id = $2 AND status IN ('queued', 'running')) AS user_active
  let row = tx.query_one(sql, params=[repository_id.0, actor_id.0])
  (row.get_name("repo_active"), row.get_name("user_active"))
}
