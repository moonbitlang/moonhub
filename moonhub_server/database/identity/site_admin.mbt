///|
pub async fn is_site_admin(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Bool {
  tx.query_opt(
    (
      #|SELECT 1 FROM "user"
      #|WHERE id = ? AND status = 'active' AND is_site_admin = 1
    ),
    params=[user_id],
  )
  is Some(_)
}

///|
pub async fn active_username(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> String? {
  tx
  .query_opt(
    "SELECT name_key FROM \"user\" WHERE id = ? AND status = 'active'",
    params=[user_id],
  )
  .map(row => row.get_name("name_key"))
}

///|
pub async fn grant_site_admin(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE "user"
      #|SET is_site_admin = 1, updated_at = datetime('now')
      #|WHERE id = ? AND is_site_admin = 0
    ),
    params=[user_id],
  )
}
