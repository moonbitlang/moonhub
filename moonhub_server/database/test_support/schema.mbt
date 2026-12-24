///|
pub async fn foreign_keys_valid(client : @database.Database) -> Bool {
  let unvalidated_foreign_keys =
    // language = SQL
    #|SELECT conname::text
    #|FROM pg_constraint
    #|WHERE contype = 'f'
    #|  AND connamespace = current_schema()::regnamespace
    #|  AND NOT convalidated
  client.query_all(unvalidated_foreign_keys).is_empty()
}

///|
pub async fn schema_version(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT version
    #|FROM moonhub_schema
  client.query_one(sql).get_name("version")
}

///|
pub struct LastUsedTablesRow {
  name : String
}

///|
pub async fn last_used_tables(
  client : @database.Database,
) -> Array[LastUsedTablesRow] {
  let sql =
    // language = SQL
    #|SELECT table_name::text AS name
    #|FROM information_schema.columns
    #|WHERE table_schema = current_schema()
    #|  AND column_name = 'last_used_at'
    #|  AND table_name IN ('access_token', 'ssh_key', 'repository_deploy_key')
    #|ORDER BY table_name
  client.query_all(sql).map(row => { name: row.get_name("name"), })
}

///|
pub async fn advance_token_sequence(db : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|SELECT setval(pg_get_serial_sequence('access_token', 'id'), 40)
  db.batch_execute(sql)
}
