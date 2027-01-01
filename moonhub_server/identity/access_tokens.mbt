///|
pub using @queries {type AccessToken}

///|
pub fn valid_access_token(token : String) -> Bool {
  token.length() == 67 &&
  token.has_prefix("mh_") &&
  token[3:].iter().all(ch => ch.is_ascii_digit() || (ch >= 'a' && ch <= 'f'))
}

///|
fn valid_token_name(name : String) -> Bool {
  !name.trim().is_empty() &&
  name.length() <= 100 &&
  name.iter().all(ch => ch.to_int() >= 32 && ch.to_int() != 127)
}

///|
pub using @permissions {type Permission, type TokenPermissions}

///|
async fn require_token_capacity(
  tx : @database.DbTransaction,
  user_id : @domain.UserId,
) -> Unit {
  tx.lock(AccessTokenQuota(user_id.0))
  let count : Int64 = @queries.count_active_tokens(tx, user_id)

  guard count < 20L else {
    raise @domain.BadRequest(
      message="revoke an existing token before creating another",
    )
  }
}

///|
pub async fn create_access_token(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  name : String,
  permission : String,
  days : Int32,
) -> String {
  guard valid_token_name(name) && days >= 1 && days <= 365 else {
    raise @domain.BadRequest(message="invalid token name, permission or expiry")
  }
  guard !permission.is_empty() else {
    raise @domain.BadRequest(message="select at least one token permission")
  }
  guard TokenPermissions::parse(permission) is Some(permission) else {
    raise @domain.BadRequest(message="invalid token permission")
  }
  let token = "mh_" + random_hex(32)
  pool.with_transaction(tx => {
    guard @queries.is_active(tx, actor.id) else {
      raise @domain.Forbidden(message="active account required")
    }
    require_token_capacity(tx, actor.id)
    ignore(
      @queries.insert_token(
        tx,
        actor.id,
        name.trim().to_owned(),
        hash_token(token),
        permission,
        days.to_int64(),
      ),
    )
  })
  token
}

///|
pub async fn access_tokens(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[AccessToken] {
  @queries.access_tokens(pool, actor.id)
}

///|
pub async fn revoke_access_token(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
) -> Unit {
  pool.with_transaction(tx => {
    guard @queries.revoke_access_token(tx, id, actor.id) == 1 else {
      raise @domain.NotFound(message="access token not found")
    }
  })
}

///|
// Tokens grant a subset of current user permissions; they never create a role.
// write = collaboration mutations, execute = write + CI execution, merge =
// write + merge submission. The ssh permission adds SSH key management to
// read access. Execution, merging and SSH key management are independent.
pub async fn authenticate_access_token(
  pool : @database.Database,
  token : String,
  required : String,
) -> @domain.CurrentUser {
  pool.with_read_snapshot(reader => {
    authenticate_account(reader, token, required).actor
  })
}

///|
/// Check the token as part of the transaction that uses its authority.
pub async fn authenticate_access_token_tx(
  tx : @database.DbTransaction,
  token : String,
  required : String,
) -> @domain.CurrentUser {
  @queries.lock_token(tx, hash_token(token))
  authenticate_account(tx.reader(), token, required).actor
}

///|
pub struct AuthenticatedAccountToken {
  actor : @domain.CurrentUser
  permissions : Array[String]
  expires_at : String
}

///|
pub async fn authenticate_access_token_summary(
  pool : @database.Database,
  token : String,
  required : String,
) -> AuthenticatedAccountToken {
  pool.with_read_snapshot(reader => {
    let access = authenticate_account(reader, token, required)
    let permissions = @permissions.Permission::ordered()
      .filter(permission => access.permission.allows_permission(permission))
      .map(permission => permission.key())
    { actor: access.actor, permissions, expires_at: access.expires_at, }
  })
}

///|
/// Report the credential's write capability alongside its authenticated reader.
/// Callers must still check repository membership and management rights.
pub async fn authenticate_account_reader(
  pool : @database.Database,
  token : String,
) -> (@domain.CurrentUser, Bool) {
  pool.with_read_snapshot(reader => {
    let access = authenticate_account(reader, token, "read")
    (access.actor, access.permission.allows("write"))
  })
}

///|
async fn authenticate_account(
  reader : @database.DbReadSnapshot,
  token : String,
  required : String,
) -> AuthenticatedToken {
  guard valid_access_token(token) else {
    raise @domain.Unauthorized(message="valid access token required")
  }
  let access = load_access_token(reader, hash_token(token))
  require_unscoped_token(access)
  require_access_permission(access, required)
  access
}

///|
// The HTTP transport and trusted receive hooks identify the token by its stored
// hash.
pub async fn authenticate_git_token(
  pool : @database.Database,
  token_hash : String,
  write~ : Bool,
) -> @domain.CurrentUser {
  pool.with_read_snapshot(reader => {
    let access = load_access_token(reader, token_hash)
    require_unscoped_token(access)
    guard !write || access.permission.allows("git:write") else {
      raise @domain.Forbidden(message="access token lacks git:write permission")
    }
    access.actor
  })
}

///|
using @queries {type AuthenticatedToken}

///|
async fn load_access_token(
  reader : @database.DbReadSnapshot,
  token_hash : String,
) -> AuthenticatedToken {
  match @queries.find_token(reader, token_hash) {
    Missing =>
      raise @domain.Unauthorized(
        message="access token expired, revoked or invalid",
      )
    InvalidPermissions =>
      raise @domain.Unauthorized(message="invalid token permission")
    Valid(row) => row
  }
}

///|
fn require_unscoped_token(access : AuthenticatedToken) -> Unit raise {
  guard access.delegation is None else {
    raise @domain.Forbidden(message="repository token cannot be used here")
  }
}

///|
fn require_access_permission(
  access : AuthenticatedToken,
  required : String,
) -> Unit raise {
  guard access.permission.allows(required) else {
    raise @domain.Forbidden(message="access token lacks \{required} permission")
  }
}
