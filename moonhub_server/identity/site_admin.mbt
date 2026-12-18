///|
/// Grants site administrator access to an active account and returns its username.
pub async fn grant_site_admin(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  user_id : @domain.UserId,
) -> String {
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard @queries.is_site_admin(tx, actor.id) else {
        raise @domain.Forbidden(message="site administrator required")
      }
      guard @queries.active_username(tx, user_id) is Some(target) else {
        raise @domain.NotFound(message="active user not found")
      }
      let _ = @queries.grant_site_admin(tx, user_id)

      target
    })
  })
}
