///|
pub async fn environment_names(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
) -> Array[String] {
  let sql =
    // language = SQL
    #|SELECT name
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
    #|ORDER BY name
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => row.get_name("name"))
}

///|
pub async fn has_environment(
  tx : @database.DbTransaction,
  repository_id : @ids.RepositoryId,
  name : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_deployment_environment
    #|WHERE repository_id = $1
    #|  AND name = $2
  tx.query_opt(sql, params=[repository_id.0, name]) is Some(_)
}
