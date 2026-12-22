///|
pub async fn is_site_admin(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active'
    #|  AND is_site_admin = TRUE
  tx.query_opt(sql, params=[user_id.0]) is Some(_)
}

///|
pub async fn active_username(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> String? {
  let sql =
    // language = SQL
    #|SELECT name_key
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active'
  tx.query_opt(sql, params=[user_id.0]).map(row => row.get_name("name_key"))
}

///|
pub async fn grant_site_admin(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE "user"
    #|SET
    #|  is_site_admin = TRUE,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND is_site_admin = FALSE
  tx.execute(sql, params=[user_id.0])
}
