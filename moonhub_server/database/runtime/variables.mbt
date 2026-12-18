///|
pub async fn list_variables(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
) -> Array[@v1.Variable] {
  client
  .query_all(
    "SELECT name, value, version, created_at, updated_at FROM repository_variable WHERE repository_id = ? ORDER BY name",
    params=[repository_id],
  )
  .map(row => variable_from_row(row))
}

///|
// Call within the same transaction that publishes the immutable run snapshot.
pub async fn snapshot_variables(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> Map[String, String] {
  let values : Map[String, String] = Map([])
  for
    row in tx.query_all(
      "SELECT name, value FROM repository_variable WHERE repository_id = ? ORDER BY name",
      params=[repository_id],
    ) {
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
  tx
  .query_opt(
    "SELECT version FROM repository_variable WHERE repository_id = ? AND name = ?",
    params=[repository_id, name],
  )
  .map(row => row.get_name("version"))
}

///|
pub async fn save_variable(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  value : String,
) -> @v1.Variable {
  let row = tx.query_one(
    "INSERT INTO repository_variable (repository_id, name, value) VALUES (?, ?, ?) ON CONFLICT(repository_id, name) DO UPDATE SET value = excluded.value, version = excluded.version, updated_at = datetime('now') RETURNING name, value, version, created_at, updated_at",
    params=[repository_id, name, value],
  )
  variable_from_row(row)
}

///|
pub async fn delete_variable(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  name : String,
  version : @v1.Version,
) -> Int32 {
  tx.execute(
    "DELETE FROM repository_variable WHERE repository_id = ? AND name = ? AND version = ?",
    params=[repository_id, name, version],
  )
}

///|
fn variable_from_row(row : @database.DbRow) -> @v1.Variable raise {
  {
    name: row.get_name("name"),
    value: row.get_name("value"),
    version: row.get_name("version"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}
