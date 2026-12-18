///|
pub struct UserSshKey {
  id : Int64
  title : String
  fingerprint : String
  created_at : String
  last_used_at : String?
  revoked_at : String?
}

///|
fn user_key(row : @database.DbRow) -> UserSshKey raise {
  {
    id: row.get_name("id"),
    title: row.get_name("title"),
    fingerprint: row.get_name("fingerprint"),
    created_at: row.get_name("created_at"),
    last_used_at: row.get_name("last_used_at"),
    revoked_at: row.get_name("revoked_at"),
  }
}

///|
pub async fn list_user_keys(
  client : @database.DbClient,
  user : @domain.UserId,
) -> Array[UserSshKey] {
  client
  .query_all(
    (
      #|SELECT id, title, fingerprint, created_at, last_used_at, revoked_at
      #|FROM ssh_key WHERE user_id = ?
      #|ORDER BY (revoked_at IS NOT NULL), id DESC
    ),
    params=[user],
  )
  .map(user_key)
}

///|
pub async fn active_user_key(
  client : @database.DbClient,
  user : @domain.UserId,
  id : Int64,
) -> UserSshKey {
  let row = client.query_opt(
    (
      #|SELECT id, title, fingerprint, created_at, last_used_at, revoked_at
      #|FROM ssh_key WHERE id = ? AND user_id = ? AND revoked_at IS NULL
    ),
    params=[id, user],
  )
  guard row is Some(row) else {
    raise @domain.NotFound(message="SSH key not found")
  }
  user_key(row)
}

///|
pub async fn revoke_user_key(
  client : @database.DbClient,
  user : @domain.UserId,
  id : Int64,
) -> Int32 {
  client.execute(
    (
      #|UPDATE ssh_key SET revoked_at = datetime('now')
      #|WHERE id = ? AND user_id = ? AND revoked_at IS NULL
    ),
    params=[id, user],
  )
}
