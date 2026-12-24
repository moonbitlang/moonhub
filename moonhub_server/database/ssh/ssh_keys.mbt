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
fn user_key(row : @pgclient.Row) -> UserSshKey raise {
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
  client : @database.Database,
  user : @domain.UserId,
) -> Array[UserSshKey] {
  let sql =
    // language = SQL
    #|SELECT id, title, fingerprint, created_at, last_used_at,
    #|  revoked_at
    #|FROM ssh_key
    #|WHERE user_id = $1
    #|ORDER BY (revoked_at IS NOT NULL), id DESC
  client.query_all(sql, params=[user.0]).map(user_key)
}

///|
pub async fn active_user_key(
  client : @database.Database,
  user : @domain.UserId,
  id : Int64,
) -> UserSshKey? {
  let sql =
    // language = SQL
    #|SELECT id, title, fingerprint, created_at, last_used_at,
    #|  revoked_at
    #|FROM ssh_key
    #|WHERE id = $1
    #|  AND user_id = $2
    #|  AND revoked_at IS NULL
  let row = client.query_opt(sql, params=[id, user.0])
  guard row is Some(row) else { return None }
  Some(user_key(row))
}

///|
pub async fn revoke_user_key(
  client : @database.DbTransaction,
  user : @domain.UserId,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE ssh_key
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND user_id = $2
    #|  AND revoked_at IS NULL
  lock_key(client, id, deploy=false)
  client.execute(sql, params=[id, user.0])
}
