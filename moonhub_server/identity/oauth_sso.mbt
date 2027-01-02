///|
const OAUTH_IDENTITY_SCOPES : String = "openid,profile,teams:read,cas:read,cas:write"

///|
pub(all) struct OAuthClientRegistration {
  client_id : String
  name : String
  client_type : String
  client_secret : String?
  allowed_grants : Array[String]
  max_scopes : Array[String]
  redirect_uris : Array[String]
  enabled : Bool
}

///|
pub(all) struct OAuthAuthorizeChallenge {
  client_id : String
  client_name : String
  redirect_uri : String
  scope : String
  identity_scopes : Array[String]
  api_permissions : TokenPermissions?
  state : String
  code_challenge : String
  nonce : String?
}

///|
pub(all) struct OAuthIssuedAuthCodeToken {
  access_token : String
  expires_in : Int64
  scope : String
  id_token : String?
}

///|
pub(all) struct OAuthUserinfoTeam {
  id : String
  name_key : String
  role : String
}

///|
pub(all) struct OAuthUserinfoResponse {
  sub : String
  preferred_username : String?
  name : String?
  teams : Array[OAuthUserTeam]?
  org_teams : Array[OAuthUserOrgTeam]?
}

///|
pub using @queries {
  type OAuthUserTeam,
  type OAuthUserOrgTeam,
  type OAuthClientFull,
}

///|
fn hash_oauth_client_secret(secret : String) -> String {
  hash_token("oauth_client_secret:" + secret)
}

///|
fn hash_authorization_code(code : String) -> String {
  hash_token("oauth_authorization_code:" + code)
}

///|
fn split_csv_or_lines(raw : String) -> Array[String] {
  let out : Array[String] = []
  for part in raw.replace_all(old="\r", new="\n").split("\n") {
    for item in part.split(",") {
      let trimmed = item.trim().to_owned()
      if !trimmed.is_empty() {
        out.push(trimmed)
      }
    }
  }
  out
}

///|
fn valid_oauth_client_id(value : String) -> Bool {
  let len = value.length()
  if len < 2 || len > 64 {
    return false
  }
  value
  .iter()
  .all(ch => {
    ch.is_ascii_lowercase() ||
    ch.is_ascii_digit() ||
    ch == '-' ||
    ch == '_' ||
    ch == '.'
  })
}

///|
/// RFC 0007 Section 3.1 redirect URI allowlist rule:
/// exact literal URI, no wildcards or fragments, HTTPS required except
/// loopback `http://127.0.0.1` / `http://[::1]` for local development.
pub fn valid_oauth_redirect_uri(uri : String) -> Bool {
  let trimmed = uri.trim().to_owned()
  if trimmed != uri ||
    trimmed.is_empty() ||
    trimmed.length() > 512 ||
    trimmed.contains("*") ||
    trimmed.contains("#") ||
    trimmed.iter().any(ch => ch.to_int() <= 32 || ch.to_int() == 127) {
    return false
  }
  if trimmed.has_prefix("https://") {
    let rest = trimmed[8:].to_owned()
    return !rest.is_empty() && !rest.has_prefix("/") && !rest.has_prefix("@")
  }
  if trimmed.has_prefix("http://127.0.0.1:") ||
    trimmed.has_prefix("http://127.0.0.1/") ||
    trimmed == "http://127.0.0.1" ||
    trimmed.has_prefix("http://[::1]:") ||
    trimmed.has_prefix("http://[::1]/") ||
    trimmed == "http://[::1]" {
    return true
  }
  false
}

///|
fn valid_pkce_challenge(value : String) -> Bool {
  let len = value.length()
  if len < 43 || len > 128 {
    return false
  }
  value
  .iter()
  .all(ch => {
    ch.is_ascii_alphabetic() || ch.is_ascii_digit() || ch == '-' || ch == '_'
  })
}

///|
fn valid_pkce_verifier(value : String) -> Bool {
  let len = value.length()
  if len < 43 || len > 128 {
    return false
  }
  value
  .iter()
  .all(ch => {
    ch.is_ascii_alphabetic() ||
    ch.is_ascii_digit() ||
    ch == '-' ||
    ch == '.' ||
    ch == '_' ||
    ch == '~'
  })
}

///|
/// RFC 7636 PKCE `S256`: `BASE64URL(SHA256(ASCII(code_verifier))) == code_challenge`.
pub fn pkce_s256_challenge(code_verifier : String) -> String {
  let digest = @crypto.sha256(@utf8.encode(code_verifier))
  base64url_encode(Bytes::from_array(digest))
}

///|
fn constant_time_equal(a : String, b : String) -> Bool {
  let ab = @utf8.encode(a)
  let bb = @utf8.encode(b)
  if ab.length() != bb.length() {
    return false
  }
  let mut diff = 0
  for i in 0..<ab.length() {
    diff = diff | (ab[i].to_int() ^ bb[i].to_int())
  }
  diff == 0
}

///|
fn parse_sso_scopes(raw : String) -> (Array[String], TokenPermissions?)? {
  let trimmed = raw.trim().to_owned()
  guard !trimmed.is_empty() && trimmed.length() <= 256 else { return None }
  let tokens = if trimmed.contains(",") {
    let parts = trimmed.split(",").map(s => s.trim().to_owned()).collect()
    guard !parts.any(p => p.is_empty() || p.contains(" ")) else { return None }
    parts
  } else {
    trimmed
    .split(" ")
    .filter(s => !s.is_empty())
    .map(s => s.to_owned())
    .collect()
  }
  guard !tokens.is_empty() else { return None }
  let identity_allowed = OAUTH_IDENTITY_SCOPES
    .split(",")
    .map(s => s.to_owned())
    .collect()
  let api_ordered = Permission::ordered()
  let seen : Array[String] = []
  let id_scopes : Array[String] = []
  let api_scopes : Array[String] = []
  for tok in tokens {
    guard !seen.contains(tok) else { return None }
    seen.push(tok)
    if identity_allowed.contains(tok) {
      id_scopes.push(tok)
    } else if api_ordered.any(p => p.key() == tok) {
      api_scopes.push(tok)
    } else {
      return None
    }
  }
  let ordered_id = identity_allowed.filter(s => id_scopes.contains(s))
  let api_perms = if api_scopes.is_empty() {
    None
  } else {
    let encoded = api_ordered
      .filter(p => api_scopes.contains(p.key()))
      .map(p => p.key())
      .join(",")
    match TokenPermissions::parse(encoded) {
      Some(p) => Some(p)
      None => return None
    }
  }
  Some((ordered_id, api_perms))
}

///|
fn canonical_scope_string(
  identity_scopes : Array[String],
  api_permissions : TokenPermissions?,
) -> String {
  let parts : Array[String] = identity_scopes.copy()
  if api_permissions is Some(perms) {
    for tok in perms.encode().split(",") {
      parts.push(tok.to_owned())
    }
  }
  parts.join(" ")
}

///|
fn client_allows_grant(client : OAuthClientFull, grant : String) -> Bool {
  split_csv_or_lines(client.allowed_grants).contains(grant)
}

///|
fn client_allows_scopes(
  client : OAuthClientFull,
  identity_scopes : Array[String],
  api_permissions : TokenPermissions?,
) -> Bool {
  let allowed = split_csv_or_lines(client.max_scopes)
  for s in identity_scopes {
    if !allowed.contains(s) {
      return false
    }
  }
  if api_permissions is Some(perms) {
    for tok in perms.encode().split(",") {
      if !allowed.contains(tok.to_owned()) {
        return false
      }
    }
  }
  true
}

///|
fn client_allows_redirect_uri(
  client : OAuthClientFull,
  redirect_uri : String,
) -> Bool {
  // Exact literal comparison against the registered allowlist.
  for entry in client.redirect_uris.split("\n") {
    if !entry.is_empty() && entry.to_owned() == redirect_uri {
      return true
    }
  }
  false
}

///|
/// Site-admin registration for allowlisted OAuth2 / OIDC SSO clients.
pub async fn register_oauth_client(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  client_id : String,
  name : String,
  client_type~ : String = "public",
  allowed_grants~ : Array[String] = ["authorization_code"],
  max_scopes~ : Array[String] = ["openid", "profile", "teams:read"],
  redirect_uris~ : Array[String],
  enabled~ : Bool = true,
) -> OAuthClientRegistration {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  guard valid_oauth_client_id(client_id) else {
    raise @domain.BadRequest(message="invalid OAuth client_id")
  }
  let clean_name = name.trim().to_owned()
  guard !clean_name.is_empty() && clean_name.length() <= 100 else {
    raise @domain.BadRequest(message="invalid OAuth client name")
  }
  guard client_type == "public" || client_type == "confidential" else {
    raise @domain.BadRequest(
      message="client_type must be 'public' or 'confidential'",
    )
  }
  guard !allowed_grants.is_empty() &&
    allowed_grants.all(g => g == "device_code" || g == "authorization_code") else {
    raise @domain.BadRequest(message="invalid allowed_grants")
  }
  guard !max_scopes.is_empty() &&
    parse_sso_scopes(max_scopes.join(" ")) is Some(_) else {
    raise @domain.BadRequest(message="invalid max_scopes")
  }
  if allowed_grants.contains("authorization_code") {
    guard !redirect_uris.is_empty() &&
      redirect_uris.all(valid_oauth_redirect_uri) else {
      raise @domain.BadRequest(
        message="authorization_code clients require valid exact redirect_uris",
      )
    }
  } else {
    guard redirect_uris.all(valid_oauth_redirect_uri) else {
      raise @domain.BadRequest(message="invalid redirect_uri")
    }
  }
  let (plain_secret, secret_hash) : (String?, String?) = if client_type ==
    "confidential" {
    let secret = "mhs_" + random_hex(32)
    (Some(secret), Some(hash_oauth_client_secret(secret)))
  } else {
    (None, None)
  }
  pool.with_transaction(tx => {
    ignore(
      @queries.upsert_oauth_client(
        tx,
        client_id,
        clean_name,
        client_type,
        secret_hash,
        allowed_grants.join(","),
        max_scopes.join(","),
        redirect_uris.join("\n"),
        enabled,
      ),
    )
  })
  {
    client_id,
    name: clean_name,
    client_type,
    client_secret: plain_secret,
    allowed_grants,
    max_scopes,
    redirect_uris,
    enabled,
  }
}

///|
pub async fn list_oauth_clients(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[OAuthClientFull] {
  guard actor.is_site_admin else {
    raise @domain.Forbidden(message="site administrator required")
  }
  @queries.list_oauth_clients(pool)
}

///|
/// Validate `GET`/`POST /-/oauth/authorize` parameters against the registered
/// allowlist. Rejects invalid `client_id` or unregistered `redirect_uri`
/// without redirecting (open-redirect prevention).
pub async fn validate_oauth_authorize(
  pool : @database.Database,
  response_type : String,
  client_id : String,
  redirect_uri : String,
  scope : String,
  state : String,
  code_challenge : String,
  code_challenge_method : String,
  nonce? : String,
) -> Result[OAuthAuthorizeChallenge, DeviceOAuthError] {
  guard response_type == "code" else {
    return Err(
      oauth_err("unsupported_response_type", "response_type must be 'code'"),
    )
  }
  let client = pool.with_read_snapshot(reader => {
    @queries.find_oauth_client_full(reader, client_id)
  })
  guard client is Some(c) &&
    c.enabled &&
    client_allows_grant(c, "authorization_code") else {
    return Err(
      oauth_err(
        "invalid_client", "unknown, disabled, or unauthorized OAuth client",
      ),
    )
  }
  guard valid_oauth_redirect_uri(redirect_uri) &&
    client_allows_redirect_uri(c, redirect_uri) else {
    return Err(
      oauth_err(
        "invalid_request", "redirect_uri does not exactly match an allowlisted URI for this client",
      ),
    )
  }
  guard !state.is_empty() &&
    state.length() <= 256 &&
    state.iter().all(ch => ch.to_int() > 32 && ch.to_int() < 127) else {
    return Err(
      oauth_err(
        "invalid_request", "state is required and must be printable ASCII",
      ),
    )
  }
  guard code_challenge_method == "S256" && valid_pkce_challenge(code_challenge) else {
    return Err(
      oauth_err(
        "invalid_request", "PKCE code_challenge with code_challenge_method=S256 is required",
      ),
    )
  }
  let clean_nonce : String? = match nonce {
    None => None
    Some(raw) if raw.is_empty() => None
    Some(raw) => {
      guard raw.length() <= 128 &&
        raw.iter().all(ch => ch.to_int() > 32 && ch.to_int() < 127) else {
        return Err(oauth_err("invalid_request", "invalid nonce"))
      }
      Some(raw)
    }
  }
  guard parse_sso_scopes(scope) is Some((identity_scopes, api_permissions)) else {
    return Err(
      oauth_err("invalid_scope", "requested scope is empty or invalid"),
    )
  }
  guard client_allows_scopes(c, identity_scopes, api_permissions) else {
    return Err(
      oauth_err("invalid_scope", "requested scope exceeds client max_scopes"),
    )
  }
  Ok({
    client_id: c.client_id,
    client_name: c.name,
    redirect_uri,
    scope: canonical_scope_string(identity_scopes, api_permissions),
    identity_scopes,
    api_permissions,
    state,
    code_challenge,
    nonce: clean_nonce,
  })
}

///|
/// Issue a single-use 256-bit authorization code (stored hashed, TTL 60s) after
/// explicit user approval on `POST /-/oauth/authorize`.
pub async fn issue_oauth_authorization_code(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  challenge : OAuthAuthorizeChallenge,
) -> Result[String, DeviceOAuthError] {
  let code = random_hex(32)
  pool.with_transaction(tx => {
    guard @queries.is_active(tx, actor.id) else {
      return Err(
        oauth_err("access_denied", "active account required", status=403),
      )
    }
    ignore(@queries.delete_expired_authorization_codes(tx))
    ignore(
      @queries.insert_authorization_code(
        tx,
        hash_authorization_code(code),
        challenge.client_id,
        actor.id,
        challenge.redirect_uri,
        challenge.scope,
        challenge.code_challenge,
        challenge.nonce,
      ),
    )
    Ok(code)
  })
}

///|
/// Atomically exchange a single-use authorization code + PKCE `S256` verifier
/// (and `client_secret` for confidential clients) for a short-lived `mh_...`
/// access token and optional Human OIDC `id_token` (`iss = <origin>/-/oauth`).
pub async fn exchange_oauth_authorization_code(
  pool : @database.Database,
  signer : HumanOidcSigner,
  origin : String,
  client_id : String,
  client_secret : String?,
  code : String,
  redirect_uri : String,
  code_verifier : String,
  ttl_seconds~ : Int64 = 3600L,
) -> Result[OAuthIssuedAuthCodeToken, DeviceOAuthError] {
  guard !client_id.is_empty() && !code.is_empty() && !redirect_uri.is_empty() else {
    return Err(
      oauth_err(
        "invalid_request", "client_id, code, and redirect_uri are required",
      ),
    )
  }
  guard valid_pkce_verifier(code_verifier) else {
    return Err(
      oauth_err("invalid_grant", "valid PKCE code_verifier is required"),
    )
  }
  let computed_challenge = pkce_s256_challenge(code_verifier)
  let token = "mh_" + random_hex(32)
  let exchanged : Result[
    (@domain.UserId, String, String, String, Array[String], String?),
    DeviceOAuthError,
  ] = pool.with_transaction(tx => {
    guard @queries.lock_authorization_code(tx, hash_authorization_code(code))
      is Some(row) else {
      return Err(
        oauth_err("invalid_grant", "invalid or expired authorization code"),
      )
    }
    if row.already_consumed {
      println(
        "oauth2 audit: rejected replay of consumed authorization code for client=\{row.client_id} user=\{row.user_id.0}",
      )
      return Err(
        oauth_err("invalid_grant", "authorization code has already been used"),
      )
    }
    if row.expired {
      return Err(oauth_err("invalid_grant", "authorization code has expired"))
    }
    guard row.client_enabled &&
      row.client_id == client_id &&
      split_csv_or_lines(row.allowed_grants).contains("authorization_code") else {
      return Err(
        oauth_err(
          "invalid_client",
          "OAuth client mismatch or disabled",
          status=401,
        ),
      )
    }
    if row.client_type == "confidential" {
      guard client_secret is Some(secret) &&
        !secret.is_empty() &&
        row.client_secret_hash is Some(expected_hash) &&
        constant_time_equal(hash_oauth_client_secret(secret), expected_hash) else {
        return Err(
          oauth_err(
            "invalid_client",
            "invalid client_secret for confidential OAuth client",
            status=401,
          ),
        )
      }
    }
    guard row.redirect_uri == redirect_uri else {
      return Err(
        oauth_err(
          "invalid_grant", "redirect_uri does not match authorization request",
        ),
      )
    }
    guard constant_time_equal(computed_challenge, row.code_challenge) else {
      return Err(oauth_err("invalid_grant", "PKCE code_verifier mismatch"))
    }
    guard row.user_active else {
      return Err(
        oauth_err("access_denied", "user account is not active", status=403),
      )
    }
    guard parse_sso_scopes(row.scope) is Some((identity_scopes, api_perms)) else {
      return Err(oauth_err("invalid_scope", "stored scope is invalid"))
    }
    // Atomic single-use consumption inside this transaction.
    guard @queries.consume_authorization_code(tx, row.id) == 1 else {
      return Err(
        oauth_err("invalid_grant", "authorization code could not be consumed"),
      )
    }
    let token_name = "OAuth SSO (\{row.client_name})"
    let truncated_name = if token_name.length() > 100 {
      token_name[:100].to_owned()
    } else {
      token_name
    }
    ignore(
      @queries.insert_oauth_access_token(
        tx,
        row.user_id,
        truncated_name,
        hash_token(token),
        api_perms,
        identity_scopes.join(","),
        ttl_seconds,
      ),
    )
    Ok(
      (
        row.user_id,
        row.name_key,
        row.display_name,
        row.scope,
        identity_scopes,
        row.nonce,
      ),
    )
  })
  match exchanged {
    Err(err) => Err(err)
    Ok((user_id, name_key, display_name, scope, identity_scopes, nonce)) => {
      let id_token = if identity_scopes.contains("openid") {
        Some(
          signer.sign_id_token(
            origin,
            client_id,
            user_id,
            name_key,
            display_name,
            nonce?,
            include_profile=identity_scopes.contains("profile"),
            ttl_seconds~,
          ),
        )
      } else {
        None
      }
      Ok({ access_token: token, expires_in: ttl_seconds, scope, id_token, })
    }
  }
}

///|
/// Authenticate a Bearer `mh_...` token for Organization/Service CAS operations.
/// Accepts either:
///   1. Standard unscoped account tokens with `"write"` (for write/read) or `"read"` (for read), OR
///   2. Least-privilege OAuth SSO tokens carrying `"cas:write"` (for write/read) or `"cas:read"` (for read).
/// Always rejects repository-delegated tokens, revoked/expired tokens, and inactive users.
pub async fn authenticate_cas_access_token(
  pool : @database.Database,
  token : String,
  write~ : Bool,
) -> @domain.CurrentUser {
  guard valid_access_token(token) else {
    raise @domain.Unauthorized(message="valid access token required")
  }
  let token_hash = hash_token(token)
  let required_api = if write { "write" } else { "read" }
  let required_cas = if write { "cas:write" } else { "cas:read" }
  pool.with_read_snapshot(reader => {
    match @queries.find_token(reader, token_hash) {
      Valid(access) => {
        require_unscoped_token(access)
        if access.permission.allows(required_api) {
          return access.actor
        }
        if @queries.find_oauth_cas_token(reader, token_hash) is Some(oauth) {
          let scopes = split_csv_or_lines(oauth.oauth_scopes)
          if scopes.contains("cas:write") ||
            (!write && scopes.contains("cas:read")) {
            return oauth.actor
          }
        }
        raise @domain.Forbidden(
          message="access token lacks \{required_cas} or \{required_api} permission",
        )
      }
      InvalidPermissions =>
        match @queries.find_oauth_cas_token(reader, token_hash) {
          Some(oauth) => {
            let scopes = split_csv_or_lines(oauth.oauth_scopes)
            if scopes.contains("cas:write") ||
              (!write && scopes.contains("cas:read")) {
              oauth.actor
            } else {
              raise @domain.Forbidden(
                message="access token lacks \{required_cas} permission",
              )
            }
          }
          None =>
            raise @domain.Unauthorized(
              message="access token expired, revoked or invalid",
            )
        }
      Missing =>
        raise @domain.Unauthorized(
          message="access token expired, revoked or invalid",
        )
    }
  })
}

///|
/// Authenticate a Bearer `mh_...` OAuth SSO access token for `GET /-/oauth/userinfo`
/// and load live user profile + team memberships.
/// Rejects Workflow OIDC JWTs, revoked/expired tokens, and non-SSO tokens.
pub async fn load_oauth_userinfo(
  pool : @database.Database,
  token : String,
) -> OAuthUserinfoResponse {
  guard valid_access_token(token) else {
    raise @domain.Unauthorized(
      message="valid OAuth bearer access token required",
    )
  }
  pool.with_read_snapshot(reader => {
    guard @queries.find_oauth_userinfo_token(reader, hash_token(token))
      is Some(info) else {
      raise @domain.Unauthorized(
        message="OAuth access token expired, revoked, or lacks identity scope",
      )
    }
    let scopes = split_csv_or_lines(info.oauth_scopes)
    guard scopes.contains("openid") ||
      scopes.contains("profile") ||
      scopes.contains("teams:read") else {
      raise @domain.Forbidden(message="access token lacks userinfo scope")
    }
    let (teams, org_teams) = if scopes.contains("teams:read") {
      (
        Some(@queries.user_team_memberships(reader, info.user_id)),
        Some(@queries.user_org_team_memberships(reader, info.user_id)),
      )
    } else {
      (None, None)
    }
    {
      sub: "user:\{info.user_id.0}",
      preferred_username: if scopes.contains("profile") {
        Some(info.name_key)
      } else {
        None
      },
      name: if scopes.contains("profile") {
        Some(info.display_name)
      } else {
        None
      },
      teams,
      org_teams,
    }
  })
}
