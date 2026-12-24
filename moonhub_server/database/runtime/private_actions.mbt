///|
pub async fn private_dependency(
  tx : @database.DbTransaction,
  repository_id : @ids.RepositoryId,
  target : String,
) -> Unit? {
  // language = SQL
  let sql =
    #|SELECT id
    #|FROM pipeline_dependency_grant
    #|WHERE repository_id = $1
    #|  AND kind = 'github'
    #|  AND target = $2
  tx.query_opt(sql, params=[repository_id.0, target]).map(_ => ())
}
