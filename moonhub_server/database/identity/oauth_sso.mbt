///|
pub(all) struct OAuthClientFull {
  client_id : String
  name : String
  client_type : String
  client_secret_hash : String?
  allowed_grants : String
  max_scopes : String
  redirect_uris : String
  enabled : Bool
}

///|
fn decode_oauth_client_full(row : @pgclient.Row) -> OAuthClientFull raise {
  {
    client_id: row.get_name("client_id"),
    name: row.get_name("name"),
    client_type: row.get_name("client_type"),
    client_secret_hash: row.get_name("client_secret_hash"),
    allowed_grants: row.get_name("allowed_grants"),
    max_scopes: row.get_name("max_scopes"),
    redirect_uris: row.get_name("redirect_uris"),
    enabled: row.get_name("enabled"),
  }
}

///|
pub async fn find_oauth_client_full(
  reader : @database.DbReadSnapshot,
  client_id : String,
) -> OAuthClientFull? {
  let sql =
    // language = SQL
    #|SELECT client_id, name, client_type, client_secret_hash, allowed_grants,
    #|  max_scopes, redirect_uris, enabled
    #|FROM oauth_client
    #|WHERE client_id = $1
  reader.query_opt(sql, params=[client_id]).map(decode_oauth_client_full)
}

///|
pub async fn upsert_oauth_client(
  tx : @database.DbTransaction,
  client_id : String,
  name : String,
  client_type : String,
  client_secret_hash : String?,
  allowed_grants : String,
  max_scopes : String,
  redirect_uris : String,
  enabled : Bool,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO oauth_client (
    #|  client_id, name, client_type, client_secret_hash,
    #|  allowed_grants, max_scopes, redirect_uris, enabled
    #|)
    #|VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
    #|ON CONFLICT (client_id) DO UPDATE
    #|SET
    #|  name = excluded.name,
    #|  client_type = excluded.client_type,
    #|  client_secret_hash = excluded.client_secret_hash,
    #|  allowed_grants = excluded.allowed_grants,
    #|  max_scopes = excluded.max_scopes,
    #|  redirect_uris = excluded.redirect_uris,
    #|  enabled = excluded.enabled
  tx.execute(sql, params=[
    client_id, name, client_type, client_secret_hash, allowed_grants, max_scopes,
    redirect_uris, enabled,
  ])
}

///|
pub async fn list_oauth_clients(
  client : @database.Database,
) -> Array[OAuthClientFull] {
  let sql =
    // language = SQL
    #|SELECT client_id, name, client_type, client_secret_hash, allowed_grants,
    #|  max_scopes, redirect_uris, enabled
    #|FROM oauth_client
    #|ORDER BY client_id
  client.query_all(sql).map(decode_oauth_client_full)
}

///|
pub async fn delete_expired_authorization_codes(
  tx : @database.DbTransaction,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM oauth_authorization_code
    #|WHERE expires_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  tx.execute(sql)
}

///|
pub async fn insert_authorization_code(
  tx : @database.DbTransaction,
  code_hash : String,
  client_id : String,
  user_id : @domain.UserId,
  redirect_uri : String,
  scope : String,
  code_challenge : String,
  nonce : String?,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO oauth_authorization_code (
    #|  code_hash, client_id, user_id, redirect_uri, scope,
    #|  code_challenge, code_challenge_method, nonce, expires_at
    #|)
    #|VALUES (
    #|  $1, $2, $3, $4, $5, $6, 'S256', $7,
    #|  to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '60 seconds', 'YYYY-MM-DD HH24:MI:SS')
    #|)
  tx.execute(sql, params=[
    code_hash,
    client_id,
    user_id.0,
    redirect_uri,
    scope,
    code_challenge,
    nonce,
  ])
}

///|
pub(all) struct AuthorizationCodeRow {
  id : Int64
  client_id : String
  client_name : String
  client_type : String
  client_secret_hash : String?
  client_enabled : Bool
  allowed_grants : String
  user_id : @domain.UserId
  name_key : String
  display_name : String
  user_active : Bool
  redirect_uri : String
  scope : String
  code_challenge : String
  nonce : String?
  expired : Bool
  already_consumed : Bool
}

///|
pub async fn lock_authorization_code(
  tx : @database.DbTransaction,
  code_hash : String,
) -> AuthorizationCodeRow? {
  let sql =
    // language = SQL
    #|SELECT
    #|  ac.id,
    #|  ac.client_id,
    #|  c.name AS client_name,
    #|  c.client_type,
    #|  c.client_secret_hash,
    #|  c.enabled AS client_enabled,
    #|  c.allowed_grants,
    #|  ac.user_id,
    #|  u.name_key,
    #|  u.display_name,
    #|  (u.status = 'active') AS user_active,
    #|  ac.redirect_uri,
    #|  ac.scope,
    #|  ac.code_challenge,
    #|  ac.nonce,
    #|  (ac.expires_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')) AS expired,
    #|  (ac.consumed_at IS NOT NULL) AS already_consumed
    #|FROM oauth_authorization_code ac
    #|JOIN oauth_client c ON c.client_id = ac.client_id
    #|JOIN "user" u ON u.id = ac.user_id
    #|WHERE ac.code_hash = $1
    #|FOR UPDATE OF ac
  tx
  .query_opt(sql, params=[code_hash])
  .map(r => {
    id: r.get_name("id"),
    client_id: r.get_name("client_id"),
    client_name: r.get_name("client_name"),
    client_type: r.get_name("client_type"),
    client_secret_hash: r.get_name("client_secret_hash"),
    client_enabled: r.get_name("client_enabled"),
    allowed_grants: r.get_name("allowed_grants"),
    user_id: @ids.Id::new(r.get_name("user_id")),
    name_key: r.get_name("name_key"),
    display_name: r.get_name("display_name"),
    user_active: r.get_name("user_active"),
    redirect_uri: r.get_name("redirect_uri"),
    scope: r.get_name("scope"),
    code_challenge: r.get_name("code_challenge"),
    nonce: r.get_name("nonce"),
    expired: r.get_name("expired"),
    already_consumed: r.get_name("already_consumed"),
  })
}

///|
pub async fn consume_authorization_code(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE oauth_authorization_code
    #|SET consumed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
    #|  AND consumed_at IS NULL
    #|  AND expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  tx.execute(sql, params=[id])
}

///|
pub async fn revoke_user_authorization_codes(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE oauth_authorization_code
    #|SET consumed_at = COALESCE(
    #|  consumed_at,
    #|  to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|)
    #|WHERE user_id = $1 AND consumed_at IS NULL
  tx.execute(sql, params=[user_id.0])
}

///|
/// Insert a short-lived OAuth2 SSO access token into `access_token`.
/// When `api_permissions` is `None` (identity-only scopes such as `openid profile
/// teams:read`), stores `permission = 'oauth'` and `permission_set = NULL`,
/// ensuring `/-/api/v1` rejects it while `/-/oauth/userinfo` accepts it and
/// standard revocation/password-reset flows apply automatically.
pub async fn insert_oauth_access_token(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
  name : String,
  token_hash : String,
  api_permissions : @permissions.TokenPermissions?,
  oauth_scopes : String,
  expires_seconds : Int64,
) -> Int32 {
  let (primary, perm_set) : (String, String?) = match api_permissions {
    Some(perms) => (perms.primary(), Some(perms.encode()))
    None => ("oauth", None)
  }
  let sql =
    // language = SQL
    #|INSERT INTO access_token (
    #|  user_id, name, token_hash, permission, permission_set, oauth_scopes, expires_at
    #|)
    #|VALUES (
    #|  $1, $2, $3, $4, $5, $6,
    #|  to_char(
    #|    clock_timestamp() AT TIME ZONE 'UTC' + ($7::bigint) * interval '1 second',
    #|    'YYYY-MM-DD HH24:MI:SS'
    #|  )
    #|)
  tx.execute(sql, params=[
    user_id.0,
    name,
    token_hash,
    primary,
    perm_set,
    oauth_scopes,
    expires_seconds,
  ])
}

///|
pub(all) struct OAuthUserinfoToken {
  user_id : @domain.UserId
  name_key : String
  display_name : String
  oauth_scopes : String
}

///|
pub async fn find_oauth_userinfo_token(
  reader : @database.DbReadSnapshot,
  token_hash : String,
) -> OAuthUserinfoToken? {
  let sql =
    // language = SQL
    #|SELECT u.id, u.name_key, u.display_name, a.oauth_scopes
    #|FROM access_token a
    #|JOIN "user" u ON u.id = a.user_id
    #|LEFT JOIN delegated_access_token d ON d.token_id = a.id
    #|WHERE a.token_hash = $1
    #|  AND a.revoked_at IS NULL
    #|  AND a.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND a.oauth_scopes <> ''
    #|  AND d.token_id IS NULL
    #|  AND u.status = 'active'
  reader
  .query_opt(sql, params=[token_hash])
  .map(r => {
    user_id: @ids.Id::new(r.get_name("id")),
    name_key: r.get_name("name_key"),
    display_name: r.get_name("display_name"),
    oauth_scopes: r.get_name("oauth_scopes"),
  })
}

///|
pub(all) struct OAuthCasToken {
  actor : @domain.CurrentUser
  oauth_scopes : String
}

///|
pub async fn find_oauth_cas_token(
  reader : @database.DbReadSnapshot,
  token_hash : String,
) -> OAuthCasToken? {
  let sql =
    // language = SQL
    #|SELECT u.id, u.name_key, u.display_name, u.is_site_admin, a.oauth_scopes
    #|FROM access_token a
    #|JOIN "user" u ON u.id = a.user_id
    #|LEFT JOIN delegated_access_token d ON d.token_id = a.id
    #|WHERE a.token_hash = $1
    #|  AND a.revoked_at IS NULL
    #|  AND a.expires_at > to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  AND a.oauth_scopes <> ''
    #|  AND d.token_id IS NULL
    #|  AND u.status = 'active'
  reader
  .query_opt(sql, params=[token_hash])
  .map(r => {
    actor: {
      id: @ids.Id::new(r.get_name("id")),
      name_key: r.get_name("name_key"),
      display_name: r.get_name("display_name"),
      is_site_admin: r.get_name("is_site_admin"),
      time_zone: None,
    },
    oauth_scopes: r.get_name("oauth_scopes"),
  })
}

///|
pub(all) struct OAuthUserTeam {
  id : Int64
  name_key : String
  role : String
}

///|
pub(all) struct OAuthUserOrgTeam {
  org : String
  slug : String
  role : String
}

///|
pub async fn user_team_memberships(
  reader : @database.DbReadSnapshot,
  user_id : @domain.UserId,
) -> Array[OAuthUserTeam] {
  let sql =
    // language = SQL
    #|SELECT o.id, o.name_key, om.role
    #|FROM organization_member om
    #|JOIN organization o ON o.id = om.organization_id
    #|WHERE om.user_id = $1
    #|ORDER BY o.name_key
  reader
  .query_all(sql, params=[user_id.0])
  .map(r => {
    id: r.get_name("id"),
    name_key: r.get_name("name_key"),
    role: r.get_name("role"),
  })
}

///|
pub async fn user_org_team_memberships(
  reader : @database.DbReadSnapshot,
  user_id : @domain.UserId,
) -> Array[OAuthUserOrgTeam] {
  let sql =
    // language = SQL
    #|SELECT o.name_key AS org, t.slug, tm.role
    #|FROM team_member tm
    #|JOIN team t
    #|  ON t.id = tm.team_id
    #| AND t.organization_id = tm.organization_id
    #|JOIN organization o ON o.id = tm.organization_id
    #|WHERE tm.user_id = $1
    #|ORDER BY o.name_key, t.slug
  reader
  .query_all(sql, params=[user_id.0])
  .map(r => {
    org: r.get_name("org"),
    slug: r.get_name("slug"),
    role: r.get_name("role"),
  })
}
