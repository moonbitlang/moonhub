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
  client : @database.Database,
  repo : @domain.RepositoryId,
) -> Array[DeployKey] {
  let sql =
    // language = SQL
    #|SELECT k.*, u.name_key AS creator
    #|FROM repository_deploy_key k
    #|JOIN "user" u ON u.id = k.creator_id
    #|WHERE k.repository_id = $1
    #|ORDER BY (k.revoked_at IS NOT NULL), k.id DESC
  client
  .query_all(sql, params=[repo.0])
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
  let sql =
    // language = SQL
    #|INSERT INTO repository_deploy_key (repository_id, title, public_key, fingerprint, write_access, creator_id)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|RETURNING id
  tx
  .query_one(sql, params=[
    repo.0,
    title,
    public_key,
    fingerprint,
    write_access,
    actor.0,
  ])
  .get_name("id")
}

///|
pub async fn deploy_key_access(
  tx : @database.DbTransaction,
  key_id : Int64,
  repo : @domain.RepositoryId,
) -> Bool? {
  let sql =
    // language = SQL
    #|SELECT write_access
    #|FROM repository_deploy_key
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND revoked_at IS NULL
    #|FOR UPDATE
  lock_key(tx, key_id, deploy=true)
  let row = tx.query_opt(sql, params=[key_id, repo.0])
  guard row is Some(row) else { return None }
  Some(row.get_name("write_access"))
}

///|
pub async fn update_access(
  tx : @database.DbTransaction,
  key_id : Int64,
  write_access : Bool,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE repository_deploy_key
    #|SET write_access = $1
    #|WHERE id = $2
  ignore(tx.execute(sql, params=[write_access, key_id]))
}

///|
pub async fn revoke_deploy_key(
  tx : @database.DbTransaction,
  key_id : Int64,
  repo : @domain.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_deploy_key
    #|SET revoked_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND repository_id = $2
    #|  AND revoked_at IS NULL
  lock_key(tx, key_id, deploy=true)
  tx.execute(sql, params=[key_id, repo.0])
}

///|
pub async fn key_exists(
  tx : @database.DbTransaction,
  fingerprint : String,
  public_key : String,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM ssh_key
    #|WHERE fingerprint = $1
    #|  OR public_key = $2
    #|UNION ALL
    #|SELECT 1
    #|FROM repository_deploy_key
    #|WHERE fingerprint = $3
    #|  OR public_key = $4
    #|LIMIT 1
  tx.lock(Fingerprint(fingerprint))
  tx.query_opt(sql, params=[fingerprint, public_key, fingerprint, public_key])
  is Some(_)
}

///|
// Both key tables retain revoked fingerprints. Resolve the immutable identity
// first, then reread the mutable access or revocation state under its lock.
async fn lock_key(
  tx : @database.DbTransaction,
  id : Int64,
  deploy~ : Bool,
) -> Unit {
  let user_sql =
    // language = SQL
    #|SELECT fingerprint FROM ssh_key WHERE id=$1
  let deploy_sql =
    // language = SQL
    #|SELECT fingerprint FROM repository_deploy_key WHERE id=$1
  let sql = if deploy { deploy_sql } else { user_sql }
  if tx.query_opt(sql, params=[id]) is Some(row) {
    tx.lock(Fingerprint(row.get_name("fingerprint")))
  }
}
