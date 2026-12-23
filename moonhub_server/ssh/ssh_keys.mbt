///|
pub type UserSshKey = @queries.UserSshKey

///|
pub async fn user_ssh_keys(
  pool : @database.Database,
  user : @domain.CurrentUser,
) -> Array[UserSshKey] {
  @queries.list_user_keys(pool, user.id)
}

///|
pub async fn own_active_ssh_key(
  pool : @database.Database,
  user : @domain.CurrentUser,
  id : Int64,
) -> UserSshKey {
  guard @queries.active_user_key(pool, user.id, id) is Some(result) else {
    raise @domain.NotFound(message="SSH key not found")
  }
  result
}

///|
pub async fn revoke_own_ssh_key(
  pool : @database.Database,
  user : @domain.CurrentUser,
  id : Int64,
) -> Unit {
  let changed = pool.with_transaction(tx => {
    @queries.revoke_user_key(tx, user.id, id)
  })
  guard changed == 1 else {
    raise @domain.NotFound(message="SSH key not found")
  }
}
