///|
let select_repository_sql : String =
  // language = SQL
  #|SELECT id
  #|FROM repository
  #|WHERE namespace_id = $1
  #|  AND name = $2

///|
pub async fn find_name(
  client : @database.Database,
  team_id : Int64,
  name : String,
) -> Unit? {
  client.query_opt(select_repository_sql, params=[team_id, name]).map(_ => ())
}

///|
pub async fn register(
  client : @database.DbTransaction,
  team_id : Int64,
  name : String,
  visibility : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES ($1, $2, $3)
  client.execute(sql, params=[team_id, name, visibility])
}
