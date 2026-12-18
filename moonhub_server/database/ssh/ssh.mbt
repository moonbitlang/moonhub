///|
pub async fn insert_user_key(
  tx : @database.DbTransaction,
  user : @domain.UserId,
  title : String,
  public_key : String,
  fingerprint : String,
) -> Int64 {
  let row = tx.query_opt(
    (
      #|INSERT INTO ssh_key (user_id, title, public_key, fingerprint)
      #|VALUES (?, ?, ?, ?) ON CONFLICT (fingerprint) DO NOTHING RETURNING id
    ),
    params=[user, title, public_key, fingerprint],
  )
  guard row is Some(row) else {
    raise @domain.BadRequest(
      message="this public key is already registered (possibly revoked)",
    )
  }
  row.get_name("id")
}

///|
pub async fn active_key_user(
  client : @database.DbClient,
  key_id : Int64,
) -> @domain.CurrentUser {
  let row = client.query_opt(
    (
      #|SELECT "user".id, "user".name_key, "user".display_name, "user".is_site_admin
      #|FROM ssh_key JOIN "user" ON "user".id = ssh_key.user_id
      #|WHERE ssh_key.id = ? AND ssh_key.revoked_at IS NULL AND "user".status = 'active'
    ),
    params=[key_id],
  )
  guard row is Some(row) else {
    raise @domain.Unauthorized(message="SSH key is not authorized")
  }
  {
    id: row.get_name("id"),
    name_key: row.get_name("name_key"),
    display_name: row.get_name("display_name"),
    is_site_admin: row.get_name("is_site_admin"),
    time_zone: None,
  }
}

///|
pub async fn authorized_user_key(
  client : @database.DbClient,
  public_key : String,
) -> (Int64, String)? {
  client
  .query_opt(
    (
      #|SELECT ssh_key.id, ssh_key.public_key
      #|FROM ssh_key JOIN "user" ON "user".id = ssh_key.user_id
      #|WHERE ssh_key.public_key = ? AND ssh_key.revoked_at IS NULL
      #|  AND "user".status = 'active'
    ),
    params=[public_key],
  )
  .map(row => (row.get_name("id"), row.get_name("public_key")))
}

///|
pub async fn authorized_deploy_key(
  client : @database.DbClient,
  public_key : String,
) -> (Int64, String)? {
  client
  .query_opt(
    (
      #|SELECT k.id, k.public_key FROM repository_deploy_key k
      #|JOIN repository r ON r.id = k.repository_id
      #|WHERE k.public_key = ? AND k.revoked_at IS NULL AND r.ready = 1
    ),
    params=[public_key],
  )
  .map(row => (row.get_name("id"), row.get_name("public_key")))
}

///|
pub async fn record_usage(
  client : @database.DbClient,
  key_id : Int64,
  deploy : Bool,
) -> Unit {
  let table = if deploy { "repository_deploy_key" } else { "ssh_key" }
  let _ = client.execute(
    "UPDATE \{table} SET last_used_at = datetime('now') WHERE id = ? AND revoked_at IS NULL",
    params=[key_id],
  )
}
