///|
pub struct SshSettings {
  ssh_public_host : String
  ssh_public_port : Int64
}

///|
pub async fn ssh_settings(client : @database.Database) -> SshSettings? {
  let sql =
    // language = SQL
    #|SELECT ssh_public_host, ssh_public_port
    #|FROM site_settings
    #|WHERE id = 1
  client
  .query_opt(sql)
  .map(row => SshSettings::{
    ssh_public_host: row.get_name("ssh_public_host"),
    ssh_public_port: row.get_name("ssh_public_port"),
  })
}

///|
pub async fn set_ssh(
  client : @database.Database,
  host : String,
  port : Int64,
  actor_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO site_settings (id, ssh_public_host, ssh_public_port, updated_by_user_id)
    #|VALUES (1, $1, $2, $3)
    #|ON CONFLICT (id) DO UPDATE
    #|SET
    #|  ssh_public_host = excluded.ssh_public_host,
    #|  ssh_public_port = excluded.ssh_public_port,
    #|  updated_by_user_id = excluded.updated_by_user_id,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.execute(sql, params=[host, port, actor_id.0])
}
