///|
pub struct DeployKey {
  id : Int64
  title : String
  fingerprint : String
  write_access : Bool
  creator : String
  created_at : String
  last_used_at : String?
  revoked_at : String?
}

///|
pub async fn list_deploy_keys(
  client : @database.DbClient,
  repo : @domain.RepositoryId,
) -> Array[DeployKey] {
  client
  .query_all(
    (
      #|SELECT k.*, u.name_key AS creator FROM repository_deploy_key k
      #|JOIN "user" u ON u.id = k.creator_id WHERE k.repository_id = ?
      #|ORDER BY (k.revoked_at IS NOT NULL), k.id DESC
    ),
    params=[repo],
  )
  .map(row => {
    id: row.get_name("id"),
    title: row.get_name("title"),
    fingerprint: row.get_name("fingerprint"),
    write_access: row.get_name("write_access"),
    creator: row.get_name("creator"),
    created_at: row.get_name("created_at"),
    last_used_at: row.get_name("last_used_at"),
    revoked_at: row.get_name("revoked_at"),
  })
}

///|
pub async fn insert_deploy_key(
  tx : @database.DbTransaction,
  repo : @domain.RepositoryId,
  title : String,
  public_key : String,
  fingerprint : String,
  write_access : Bool,
  actor : @domain.UserId,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, write_access, creator_id) VALUES (?, ?, ?, ?, ?, ?) RETURNING id",
    params=[repo, title, public_key, fingerprint, write_access, actor],
  )
  .get_name("id")
}

///|
pub async fn deploy_key_access(
  tx : @database.DbTransaction,
  key_id : Int64,
  repo : @domain.RepositoryId,
) -> Bool {
  let row = tx.query_opt(
    "SELECT write_access FROM repository_deploy_key WHERE id = ? AND repository_id = ? AND revoked_at IS NULL",
    params=[key_id, repo],
  )
  guard row is Some(row) else {
    raise @domain.NotFound(message="active deploy key not found")
  }
  row.get_name("write_access")
}

///|
pub async fn update_access(
  tx : @database.DbTransaction,
  key_id : Int64,
  write_access : Bool,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE repository_deploy_key SET write_access = ? WHERE id = ?",
      params=[write_access, key_id],
    ),
  )
}

///|
pub async fn revoke_deploy_key(
  tx : @database.DbTransaction,
  key_id : Int64,
  repo : @domain.RepositoryId,
) -> Int32 {
  tx.execute(
    "UPDATE repository_deploy_key SET revoked_at = datetime('now') WHERE id = ? AND repository_id = ? AND revoked_at IS NULL",
    params=[key_id, repo],
  )
}

///|
pub async fn key_exists(
  tx : @database.DbTransaction,
  fingerprint : String,
  public_key : String,
) -> Bool {
  tx.query_opt(
    (
      #|SELECT 1 FROM ssh_key WHERE fingerprint = ? OR public_key = ?
      #|UNION ALL SELECT 1 FROM repository_deploy_key WHERE fingerprint = ? OR public_key = ? LIMIT 1
    ),
    params=[fingerprint, public_key, fingerprint, public_key],
  )
  is Some(_)
}
