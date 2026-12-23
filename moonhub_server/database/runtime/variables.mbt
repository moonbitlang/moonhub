///|
pub async fn list_variables(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[@v1.Variable] {
  let sql =
    // language = SQL
    #|SELECT name, value, version, created_at,
    #|  updated_at
    #|FROM repository_variable
    #|WHERE repository_id = $1
    #|ORDER BY name
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => variable_from_row(row))
}

///|
// Call within the same transaction that publishes the immutable run snapshot.
pub async fn snapshot_variables(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Map[String, String] {
  let sql =
    // language = SQL
    #|SELECT name, value
    #|FROM repository_variable
    #|WHERE repository_id = $1
    #|ORDER BY name
  let values : Map[String, String] = Map([])
  for row in tx.query_all(sql, params=[repository_id.0]) {
    values[row.get_name("name")] = row.get_name("value")
  }
  values
}

///|
pub async fn variable_version(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
) -> @v1.Version? {
  let sql =
    // language = SQL
    #|SELECT version
    #|FROM repository_variable
    #|WHERE repository_id = $1
    #|  AND name = $2
  tx
  .query_opt(sql, params=[repository_id.0, name])
  .map(row => @ids.Version::new(row.get_name("version")))
}

///|
pub async fn save_variable(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  value : String,
  version : Int64,
) -> @v1.Variable? {
  let create =
    // language = SQL
    #|INSERT INTO repository_variable (repository_id, name, value)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT DO NOTHING
    #|RETURNING name, value, version, created_at, updated_at
  let update =
    // language = SQL
    #|UPDATE repository_variable
    #|SET value = $3, version = DEFAULT,
    #|    updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE repository_id = $1 AND name = $2 AND version = $4
    #|RETURNING name, value, version, created_at, updated_at
  let row = if version == 0L {
    tx.query_opt(create, params=[repository_id.0, name, value])
  } else {
    tx.query_opt(update, params=[repository_id.0, name, value, version])
  }
  row.map(variable_from_row)
}

///|
pub async fn delete_variable(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  version : @v1.Version,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_variable
    #|WHERE repository_id = $1
    #|  AND name = $2
    #|  AND version = $3
  tx.execute(sql, params=[repository_id.0, name, version.0])
}

///|
fn variable_from_row(row : @pgclient.Row) -> @v1.Variable raise {
  {
    name: row.get_name("name"),
    value: row.get_name("value"),
    version: @ids.Version::new(row.get_name("version")),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}
