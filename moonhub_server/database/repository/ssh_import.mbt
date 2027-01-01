///|
pub struct NamespaceSshImportConfigRow {
  team_id : Int64
  enabled : Bool
  public_key : String
  key_version : Int64
  updated_at : String
}

///|
pub struct NamespaceSshImportHostRow {
  id : Int64
  team_id : Int64
  host : String
  port : Int64
  host_keys : String
  confirmed_at : String
}

///|
pub struct NamespaceSshImportHostCheckRow {
  team_id : Int64
  source_url : String
  host : String
  port : Int64
  challenge : String
  host_keys : String
  created_at : String
}

///|
pub async fn load_namespace_ssh_import_config(
  client : @database.Database,
  team_id : Int64,
) -> NamespaceSshImportConfigRow? {
  let sql =
    // language = SQL
    #|SELECT team_id, enabled, public_key, key_version, updated_at
    #|FROM namespace_ssh_import_config
    #|WHERE team_id = $1
  client
  .query_opt(sql, params=[team_id])
  .map(row => {
    team_id: row.get_name("team_id"),
    enabled: row.get_name("enabled"),
    public_key: row.get_name("public_key"),
    key_version: row.get_name("key_version"),
    updated_at: row.get_name("updated_at"),
  })
}

///|
pub async fn load_namespace_ssh_import_private_key(
  client : @database.Database,
  team_id : Int64,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT private_key
    #|FROM namespace_ssh_import_config
    #|WHERE team_id = $1
    #|  AND enabled = TRUE
  client
  .query_opt(sql, params=[team_id])
  .map(row => row.get_name("private_key"))
}

///|
pub async fn upsert_namespace_ssh_import_key(
  tx : @database.DbTransaction,
  team_id : Int64,
  private_key : String,
  public_key : String,
  actor_id : @domain.UserId,
) -> NamespaceSshImportConfigRow {
  let sql =
    // language = SQL
    #|INSERT INTO namespace_ssh_import_config (
    #|  team_id, enabled, private_key, public_key, key_version, updated_by
    #|)
    #|VALUES ($1, TRUE, $2, $3, 1, $4)
    #|ON CONFLICT (team_id) DO UPDATE
    #|SET enabled = TRUE,
    #|    private_key = excluded.private_key,
    #|    public_key = excluded.public_key,
    #|    key_version = namespace_ssh_import_config.key_version + 1,
    #|    updated_by = excluded.updated_by,
    #|    updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|RETURNING team_id, enabled, public_key, key_version, updated_at
  let row = tx.query_one(sql, params=[
    team_id,
    private_key,
    public_key,
    actor_id.0,
  ])
  {
    team_id: row.get_name("team_id"),
    enabled: row.get_name("enabled"),
    public_key: row.get_name("public_key"),
    key_version: row.get_name("key_version"),
    updated_at: row.get_name("updated_at"),
  }
}

///|
pub async fn set_namespace_ssh_import_enabled(
  tx : @database.DbTransaction,
  team_id : Int64,
  enabled : Bool,
  actor_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE namespace_ssh_import_config
    #|SET enabled = $2,
    #|    updated_by = $3,
    #|    updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE team_id = $1
  tx.execute(sql, params=[team_id, enabled, actor_id.0])
}

///|
pub async fn list_namespace_ssh_import_hosts(
  client : @database.Database,
  team_id : Int64,
) -> Array[NamespaceSshImportHostRow] {
  let sql =
    // language = SQL
    #|SELECT id, team_id, host, port, host_keys, confirmed_at
    #|FROM namespace_ssh_import_host
    #|WHERE team_id = $1
    #|ORDER BY host ASC, port ASC, id ASC
  client
  .query_all(sql, params=[team_id])
  .map(row => {
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    host: row.get_name("host"),
    port: row.get_name("port"),
    host_keys: row.get_name("host_keys"),
    confirmed_at: row.get_name("confirmed_at"),
  })
}

///|
pub async fn find_namespace_ssh_import_host(
  client : @database.Database,
  team_id : Int64,
  host : String,
  port : Int64,
) -> NamespaceSshImportHostRow? {
  let sql =
    // language = SQL
    #|SELECT id, team_id, host, port, host_keys, confirmed_at
    #|FROM namespace_ssh_import_host
    #|WHERE team_id = $1
    #|  AND host = $2
    #|  AND port = $3
  client
  .query_opt(sql, params=[team_id, host, port])
  .map(row => {
    id: row.get_name("id"),
    team_id: row.get_name("team_id"),
    host: row.get_name("host"),
    port: row.get_name("port"),
    host_keys: row.get_name("host_keys"),
    confirmed_at: row.get_name("confirmed_at"),
  })
}

///|
pub async fn upsert_namespace_ssh_import_host(
  tx : @database.DbTransaction,
  team_id : Int64,
  host : String,
  port : Int64,
  host_keys : String,
  actor_id : @domain.UserId,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO namespace_ssh_import_host (team_id, host, port, host_keys, confirmed_by)
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT (team_id, host, port) DO UPDATE
    #|SET host_keys = excluded.host_keys,
    #|    confirmed_by = excluded.confirmed_by,
    #|    confirmed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|RETURNING id
  tx
  .query_one(sql, params=[team_id, host, port, host_keys, actor_id.0])
  .get_name("id")
}

///|
pub async fn delete_namespace_ssh_import_host(
  tx : @database.DbTransaction,
  team_id : Int64,
  host_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM namespace_ssh_import_host
    #|WHERE team_id = $1
    #|  AND id = $2
  tx.execute(sql, params=[team_id, host_id])
}

///|
pub async fn load_namespace_ssh_import_host_check(
  client : @database.Database,
  team_id : Int64,
) -> NamespaceSshImportHostCheckRow? {
  let sql =
    // language = SQL
    #|SELECT team_id, source_url, host, port, challenge, host_keys, created_at
    #|FROM namespace_ssh_import_host_check
    #|WHERE team_id = $1
  client
  .query_opt(sql, params=[team_id])
  .map(row => {
    team_id: row.get_name("team_id"),
    source_url: row.get_name("source_url"),
    host: row.get_name("host"),
    port: row.get_name("port"),
    challenge: row.get_name("challenge"),
    host_keys: row.get_name("host_keys"),
    created_at: row.get_name("created_at"),
  })
}

///|
pub async fn save_namespace_ssh_import_host_check(
  tx : @database.DbTransaction,
  team_id : Int64,
  source_url : String,
  host : String,
  port : Int64,
  challenge : String,
  host_keys : String,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO namespace_ssh_import_host_check (
    #|  team_id, source_url, host, port, challenge, host_keys
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|ON CONFLICT (team_id) DO UPDATE
    #|SET source_url = excluded.source_url,
    #|    host = excluded.host,
    #|    port = excluded.port,
    #|    challenge = excluded.challenge,
    #|    host_keys = excluded.host_keys,
    #|    created_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  ignore(
    tx.execute(sql, params=[
      team_id, source_url, host, port, challenge, host_keys,
    ]),
  )
}

///|
pub async fn consume_namespace_ssh_import_host_check(
  tx : @database.DbTransaction,
  team_id : Int64,
  challenge : String,
) -> NamespaceSshImportHostCheckRow? {
  let sql =
    // language = SQL
    #|DELETE FROM namespace_ssh_import_host_check
    #|WHERE team_id = $1
    #|  AND challenge = $2
    #|RETURNING team_id, source_url, host, port, challenge, host_keys, created_at
  tx
  .query_opt(sql, params=[team_id, challenge])
  .map(row => {
    team_id: row.get_name("team_id"),
    source_url: row.get_name("source_url"),
    host: row.get_name("host"),
    port: row.get_name("port"),
    challenge: row.get_name("challenge"),
    host_keys: row.get_name("host_keys"),
    created_at: row.get_name("created_at"),
  })
}
