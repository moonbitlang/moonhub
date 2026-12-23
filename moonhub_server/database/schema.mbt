///|
let select_moonhub_schema_sql : String =
  // language = SQL
  #|SELECT version
  #|FROM moonhub_schema

///|
pub let database_schema_version : Int64 = 84L

///|
async fn database_asset_path(path : String) -> String {
  if @fs.exists(path) {
    path
  } else {
    "../" + path
  }
}

///|
pub async fn require_current_schema(pool : Database) -> Unit {
  let version = {
    guard pool.query_opt(select_moonhub_schema_sql) is Some(row) else {
      raise @domain.BadRequest(message="cannot read database schema version")
    }
    row.get_name("version")
  }
  guard (version : Int64) == database_schema_version else {
    raise @domain.BadRequest(message="unsupported database version")
  }
  pool.with_read_snapshot(snapshot => require_namespace_policy(snapshot))
}

///|
/// Refuse startup before serving or starting workers when old identities
/// collide with system mounts. Preserve data for the documented offline recovery.
async fn require_namespace_policy(client : DbReadSnapshot) -> Unit {
  let sql =
    // language = SQL
    #|SELECT name_key
    #|FROM team
    #|UNION
    #|SELECT name_key
    #|FROM "user"
    #|UNION
    #|SELECT name_key
    #|FROM invitation
    #|WHERE status = 'sent'
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  let rows = client.query_all(sql)
  let conflicts : Array[String] = []
  for row in rows {
    let name : String = row.get_name("name_key")
    if @domain.reserved_namespace(name) {
      conflicts.push(name)
    }
  }
  guard conflicts.is_empty() else {
    raise @domain.BadRequest(
      message="reserved namespace conflicts: " +
        conflicts.join(", ") +
        "; stop MoonHub and follow docs/api.md#reserved-namespace-recovery before restarting",
    )
  }
}
