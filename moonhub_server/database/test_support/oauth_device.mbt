///|
pub async fn expire_device_code_by_hash(
  client : @database.Database,
  device_code_hash : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE oauth_device_code SET expires_at = '2000-01-01 00:00:00' WHERE device_code_hash = $1
  client.execute(sql, params=[device_code_hash])
}

///|
pub async fn device_code_row_status(
  client : @database.Database,
  device_code_hash : String,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT status FROM oauth_device_code WHERE device_code_hash = $1
  client
  .query_opt(sql, params=[device_code_hash])
  .map(r => r.get_name("status"))
}
