///|
pub(all) struct AccessToken {
  id : Int64
  name : String
  permission : @permissions.TokenPermissions?
  expires_at : String
  revoked_at : String?
}

///|
pub async fn count_active_tokens(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS n
    #|FROM access_token a
    #|LEFT JOIN delegated_access_token d ON d.token_id = a.id
    #|LEFT JOIN access_token parent ON parent.id = d.parent_token_id
    #|WHERE a.user_id = $1
    #|  AND a.revoked_at IS NULL
    #|  AND a.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND (
    #|    d.token_id IS NULL
    #|    OR (
    #|      d.repository_id IS NOT NULL
    #|      AND parent.revoked_at IS NULL
    #|      AND parent.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    )
    #|  )
  let row = tx.query_one(sql, params=[user_id.0])
  row.get_name("n")
}

///|
pub async fn is_active(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM "user"
    #|WHERE id = $1
    #|  AND status = 'active' FOR SHARE
  tx.query_opt(sql, params=[user_id.0]) is Some(_)
}

///|
pub async fn insert_token(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  name : String,
  token_hash : String,
  permission : @permissions.TokenPermissions,
  days : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO access_token (user_id, name, token_hash, permission, permission_set, expires_at)
    #|VALUES
    #|  (
    #|    $1,
    #|    $2,
    #|    $3,
    #|    $4,
    #|    $5,
    #|    to_char(
    #|      clock_timestamp() AT TIME ZONE 'UTC' + ($6::bigint) * interval '1 day',
    #|      'YYYY-MM-DD HH24:MI:SS'
    #|    )
    #|  )
  tx.execute(sql, params=[
    user_id.0,
    name,
    token_hash,
    permission.primary(),
    permission.encode(),
    days,
  ])
}

///|
pub async fn access_tokens(
  client : @database.Database,
  user_id : @domain.UserId,
) -> Array[AccessToken] {
  let sql =
    // language = SQL
    #|SELECT
    #|  id,
    #|  name,
    #|  COALESCE(permission_set, permission) AS permission,
    #|  expires_at,
    #|  revoked_at
    #|FROM access_token
    #|WHERE user_id = $1
    #|ORDER BY (
    #|  revoked_at IS NULL
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|) DESC, id DESC
    #|LIMIT 100
  client
  .query_all(sql, params=[user_id.0])
  .map(row => {
    id: row.get_name("id"),
    name: row.get_name("name"),
    permission: @permissions.TokenPermissions::parse(row.get_name("permission")),
    expires_at: row.get_name("expires_at"),
    revoked_at: row.get_name("revoked_at"),
  })
}

///|
pub async fn revoke_access_token(
  tx : @database.DbTransaction,
  id : Int64,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE access_token
    #|SET
    #|  revoked_at = COALESCE(
    #|    revoked_at,
    #|    to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  )
    #|WHERE id = $1
    #|  AND user_id = $2
  tx.execute(sql, params=[id, user_id.0])
}

///|
pub struct AuthenticatedToken {
  actor : @domain.CurrentUser
  id : Int64
  permission : @permissions.TokenPermissions
  expires_at : String
  delegation : Int64?
  repository_id : @domain.RepositoryId?
}

///|
pub(all) enum TokenLookup {
  Missing
  InvalidPermissions
  Valid(AuthenticatedToken)
}

///|
pub async fn find_token(
  reader : @database.DbReadSnapshot,
  token_hash : String,
) -> TokenLookup {
  let sql =
    // language = SQL
    #|SELECT
    #|  u.id,
    #|  u.name_key,
    #|  u.display_name,
    #|  u.is_site_admin,
    #|  a.id AS token_id,
    #|  COALESCE(a.permission_set, a.permission) AS permission,
    #|  a.expires_at,
    #|  d.token_id AS delegation,
    #|  d.repository_id
    #|FROM access_token a
    #|JOIN "user" u ON u.id = a.user_id
    #|LEFT JOIN delegated_access_token d ON d.token_id = a.id
    #|LEFT JOIN access_token parent ON parent.id = d.parent_token_id
    #|WHERE a.token_hash = $1
    #|  AND a.revoked_at IS NULL
    #|  AND a.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND u.status = 'active'
    #|  AND (
    #|    d.token_id IS NULL
    #|    OR (
    #|      d.repository_id IS NOT NULL
    #|      AND parent.user_id = a.user_id
    #|      AND parent.revoked_at IS NULL
    #|      AND parent.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    )
    #|  )
  guard reader.query_opt(sql, params=[token_hash]) is Some(row) else {
    return Missing
  }
  guard @permissions.TokenPermissions::parse(row.get_name("permission"))
    is Some(permission) else {
    return InvalidPermissions
  }
  Valid({
    actor: {
      id: @ids.Id::new(row.get_name("id")),
      name_key: row.get_name("name_key"),
      display_name: row.get_name("display_name"),
      is_site_admin: row.get_name("is_site_admin"),
      time_zone: None,
    },
    id: row.get_name("token_id"),
    permission,
    expires_at: row.get_name("expires_at"),
    delegation: row.get_name("delegation"),
    repository_id: match (row.get_name("repository_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
  })
}

///|
pub async fn lock_token(tx : @database.DbTransaction, hash : String) -> Unit {
  let sql =
    // language = SQL
    #|SELECT a.id FROM access_token a JOIN "user" u ON u.id=a.user_id
    #|WHERE a.token_hash=$1 OR a.id IN (
    #| SELECT d.parent_token_id FROM delegated_access_token d
    #| JOIN access_token child ON child.id=d.token_id WHERE child.token_hash=$1)
    #|ORDER BY a.id FOR SHARE OF u,a
  ignore(tx.query_all(sql, params=[hash]))
}
