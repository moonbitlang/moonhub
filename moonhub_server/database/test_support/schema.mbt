///|
let unvalidated_foreign_keys : String = "SELECT conname::text FROM pg_constraint WHERE contype='f' AND connamespace=current_schema()::regnamespace AND NOT convalidated"

///|
pub async fn foreign_keys_valid(client : @database.Database) -> Bool {
  client.query_all(unvalidated_foreign_keys).is_empty()
}

///|
pub async fn schema_version(client : @database.Database) -> Int64 {
  client.query_one("SELECT version FROM moonhub_schema").get_name("version")
}

///|
pub struct LastUsedTablesRow {
  name : String
}

///|
pub async fn last_used_tables(
  client : @database.Database,
) -> Array[LastUsedTablesRow] {
  client
  .query_all(
    (
      #|SELECT table_name::text AS name FROM information_schema.columns
      #|WHERE table_schema=current_schema() AND column_name='last_used_at'
      #|AND table_name IN ('access_token','ssh_key','repository_deploy_key')
      #|ORDER BY table_name
    ),
  )
  .map(row => { name: row.get_name("name"), })
}

///|
pub async fn advance_token_sequence(db : @database.Database) -> Unit {
  db.batch_execute(
    "SELECT setval(pg_get_serial_sequence('access_token','id'),40)",
  )
}
