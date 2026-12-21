///|
pub async fn environment_names(
  client : @database.Database,
  repository_id : @ids.RepositoryId,
) -> Array[String] {
  client
  .query_all(
    "SELECT name FROM repository_deployment_environment WHERE repository_id=$1 ORDER BY name",
    params=[repository_id.0],
  )
  .map(row => row.get_name("name"))
}

///|
pub async fn has_environment(
  tx : @database.DbTransaction,
  repository_id : @ids.RepositoryId,
  name : String,
) -> Bool {
  tx.query_opt(
    "SELECT id FROM repository_deployment_environment WHERE repository_id=$1 AND name=$2",
    params=[repository_id.0, name],
  )
  is Some(_)
}
