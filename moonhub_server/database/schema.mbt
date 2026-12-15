///|
pub let database_schema_version : Int64 = 77L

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
  let version = pool.with_client(client => {
    let sql = "SELECT version FROM moonhub_schema"
    guard client.query_opt(sql) is Some(row) else {
      raise @domain.BadRequest(message="cannot read database schema version")
    }
    row.get_name("version")
  })
  guard (version : Int64) == database_schema_version else {
    raise @domain.BadRequest(
      message="database requires migration; start the matching web service first",
    )
  }
  require_namespace_policy(pool)
}

///|
/// Refuse an upgrade before serving or starting workers when old identities
/// collide with system mounts. Preserve data for the documented offline recovery.
async fn require_namespace_policy(pool : Database) -> Unit {
  pool.with_client(client => {
    let rows = client.query_all(
      (
        #|SELECT name_key FROM team
        #|UNION SELECT name_key FROM "user"
        #|UNION SELECT name_key FROM invitation
        #|WHERE status = 'sent' AND expires_at > datetime('now')
      ),
    )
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
          "; stop MoonHub and follow docs/api.md#reserved-namespace-recovery before upgrading",
      )
    }
  })
}
