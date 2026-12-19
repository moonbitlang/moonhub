///|
pub type UserSshKey = @queries.UserSshKey

///|
pub async fn user_ssh_keys(
  pool : @database.Database,
  user : @domain.CurrentUser,
) -> Array[UserSshKey] {
  pool.with_client(client => @queries.list_user_keys(client, user.id))
}

///|
pub async fn own_active_ssh_key(
  pool : @database.Database,
  user : @domain.CurrentUser,
  id : Int64,
) -> UserSshKey {
  guard pool.with_client(client => @queries.active_user_key(client, user.id, id))
    is Some(result) else {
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
  let changed = pool.with_client(client => {
    @queries.revoke_user_key(client, user.id, id)
  })
  guard changed == 1 else {
    raise @domain.NotFound(message="SSH key not found")
  }
}
