///|
pub async fn save_settings(
  client : @database.Database,
  transport : String,
  host : String,
  port : Int64,
  security : String,
  auth : String,
  username : String,
  password : String,
  tls_trust : String,
  tls_root_cert_file : String,
  helo_name : String,
  from : String,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO mail_settings (
    #|  id,
    #|  transport,
    #|  smtp_host,
    #|  smtp_port,
    #|  smtp_security,
    #|  smtp_auth,
    #|  smtp_username,
    #|  smtp_password,
    #|  smtp_tls_trust,
    #|  smtp_tls_root_cert_file,
    #|  smtp_helo_name,
    #|  smtp_from,
    #|  updated_by_user_id
    #|)
    #|VALUES (1, $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)
    #|ON CONFLICT (id) DO UPDATE
    #|SET
    #|  transport = excluded.transport,
    #|  smtp_host = excluded.smtp_host,
    #|  smtp_port = excluded.smtp_port,
    #|  smtp_security = excluded.smtp_security,
    #|  smtp_auth = excluded.smtp_auth,
    #|  smtp_username = excluded.smtp_username,
    #|  smtp_password = excluded.smtp_password,
    #|  smtp_tls_trust = excluded.smtp_tls_trust,
    #|  smtp_tls_root_cert_file = excluded.smtp_tls_root_cert_file,
    #|  smtp_helo_name = excluded.smtp_helo_name,
    #|  smtp_from = excluded.smtp_from,
    #|  updated_by_user_id = excluded.updated_by_user_id,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  client.execute(sql, params=[
    transport,
    host,
    port,
    security,
    auth,
    username,
    password,
    tls_trust,
    tls_root_cert_file,
    helo_name,
    from,
    user_id.0,
  ])
}
