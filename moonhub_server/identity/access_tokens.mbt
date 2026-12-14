///|
pub struct AccessToken {
  id : Int64
  name : String
  permission : String
  expires_at : String
  revoked_at : String?
  last_used_at : String?
}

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
fn valid_access_permission(permission : String) -> Bool {
  let selected = permission.split(",").map(value => value.to_owned()).collect()
  let available = ["read", "write", "execute", "merge", "ssh", "git:write"]
  let normalized = available.filter(value => selected.contains(value))
  selected.length() > 0 &&
  normalized.length() == selected.length() &&
  normalized.join(",") == permission
}

///|
async fn require_token_capacity(
  tx : @database.DbTransaction,
  user_id : Int64,
) -> Unit {
  let count : Int64 = tx
    .query_one(
      (
        #|SELECT COUNT(*) AS n FROM access_token a
        #|LEFT JOIN delegated_access_token d ON d.token_id = a.id
        #|LEFT JOIN access_token parent ON parent.id = d.parent_token_id
        #|WHERE a.user_id = ? AND a.revoked_at IS NULL AND a.expires_at > datetime('now')
        #|AND (d.token_id IS NULL OR (d.repository_id IS NOT NULL
        #|AND parent.revoked_at IS NULL AND parent.expires_at > datetime('now')))
      ),
      params=[user_id],
    )
    .get_name("n")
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
  guard valid_access_permission(permission) else {
    raise @domain.BadRequest(message="invalid token permission")
  }
  let primary_permission = permission.split(",").next().unwrap().to_owned()
  let token = "mh_" + random_hex(32)
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard tx.query_opt(
          "SELECT id FROM \"user\" WHERE id = ? AND status = 'active'",
          params=[actor.id],
        )
        is Some(_) else {
        raise @domain.Forbidden(message="active account required")
      }
      require_token_capacity(tx, actor.id)
      ignore(
        tx.execute(
          "INSERT INTO access_token(user_id, name, token_hash, permission, permission_set, expires_at) VALUES (?, ?, ?, ?, ?, datetime('now', '+' || ? || ' days'))",
          params=[
            actor.id,
            name.trim().to_owned(),
            hash_token(token),
            primary_permission,
            permission,
            days.to_int64(),
          ],
        ),
      )
    })
  })
  token
}

///|
pub async fn access_tokens(
  pool : @database.Database,
  actor : @domain.CurrentUser,
) -> Array[AccessToken] {
  pool.with_client(client => {
    client
    .query_all(
      "SELECT id, name, COALESCE(permission_set, permission) AS permission, expires_at, revoked_at, last_used_at FROM access_token WHERE user_id = ? ORDER BY (revoked_at IS NULL AND expires_at > datetime('now')) DESC, id DESC LIMIT 100",
      params=[actor.id],
    )
    .map(row => {
      id: row.get_name("id"),
      name: row.get_name("name"),
      permission: row.get_name("permission"),
      expires_at: row.get_name("expires_at"),
      revoked_at: row.get_name("revoked_at"),
      last_used_at: row.get_name("last_used_at"),
    })
  })
}

///|
pub async fn revoke_access_token(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  id : Int64,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(
      tx => {
        guard tx.execute(
            "UPDATE access_token SET revoked_at = COALESCE(revoked_at, datetime('now')) WHERE id = ? AND user_id = ?",
            params=[id, actor.id],
          ) ==
          1 else {
          raise @domain.NotFound(message="access token not found")
        }
      },
      immediate=true,
    )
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
  pool.with_client(client => {
    client.with_transaction(tx => {
      authenticate_access_token_tx(tx, token, required)
    })
  })
}

///|
/// Check the token as part of the transaction that uses its authority.
pub async fn authenticate_access_token_tx(
  tx : @database.DbTransaction,
  token : String,
  required : String,
) -> @domain.CurrentUser {
  authenticate_account_tx(tx, token, required).actor
}

///|
/// Report the credential's write capability alongside its authenticated reader.
/// Callers must still check repository membership and management rights.
pub async fn authenticate_account_reader(
  pool : @database.Database,
  token : String,
) -> (@domain.CurrentUser, Bool) {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let access = authenticate_account_tx(tx, token, "read")
      (access.actor, allows_access_permission(access, "write"))
    })
  })
}

///|
async fn authenticate_account_tx(
  tx : @database.DbTransaction,
  token : String,
  required : String,
) -> AuthenticatedToken {
  guard valid_access_token(token) else {
    raise @domain.Unauthorized(message="valid access token required")
  }
  let access = load_access_token(tx, hash_token(token))
  require_unscoped_token(access)
  require_access_permission(access, required)
  touch_access_token(tx, access)
  access
}

///|
// The HTTP transport and trusted receive hooks identify the token by its stored
// hash. Rechecks during a transfer do not repeatedly write last_used_at.
pub async fn authenticate_git_token(
  pool : @database.Database,
  token_hash : String,
  write~ : Bool,
  touch~ : Bool,
) -> @domain.CurrentUser {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let access = load_access_token(tx, token_hash)
      require_unscoped_token(access)
      guard !write || access.permission.split(",").contains("git:write") else {
        raise @domain.Forbidden(
          message="access token lacks git:write permission",
        )
      }
      if touch {
        touch_access_token(tx, access)
      }
      access.actor
    })
  })
}

///|
priv struct AuthenticatedToken {
  actor : @domain.CurrentUser
  id : Int64
  permission : String
  expires_at : String
  delegation : Int64?
  repository_id : Int64?
}

///|
async fn load_access_token(
  tx : @database.DbTransaction,
  token_hash : String,
) -> AuthenticatedToken {
  guard tx.query_opt(
      (
        #|SELECT u.id, u.name_key, u.display_name, u.is_site_admin, a.id AS token_id,
        #|  COALESCE(a.permission_set, a.permission) AS permission,
        #|  a.expires_at, d.token_id AS delegation, d.repository_id
        #|FROM access_token a
        #|JOIN "user" u ON u.id = a.user_id
        #|LEFT JOIN delegated_access_token d ON d.token_id = a.id
        #|LEFT JOIN access_token parent ON parent.id = d.parent_token_id
        #|WHERE a.token_hash = ? AND a.revoked_at IS NULL AND a.expires_at > datetime('now')
        #|  AND u.status = 'active'
        #|  AND (d.token_id IS NULL OR (d.repository_id IS NOT NULL AND parent.user_id = a.user_id
        #|       AND parent.revoked_at IS NULL AND parent.expires_at > datetime('now')))
      ),
      params=[token_hash],
    )
    is Some(row) else {
    raise @domain.Unauthorized(
      message="access token expired, revoked or invalid",
    )
  }
  {
    actor: {
      id: row.get_name("id"),
      name_key: row.get_name("name_key"),
      display_name: row.get_name("display_name"),
      is_site_admin: row.get_name("is_site_admin"),
      time_zone: None,
    },
    id: row.get_name("token_id"),
    permission: row.get_name("permission"),
    expires_at: row.get_name("expires_at"),
    delegation: row.get_name("delegation"),
    repository_id: row.get_name("repository_id"),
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
  guard allows_access_permission(access, required) else {
    raise @domain.Forbidden(message="access token lacks \{required} permission")
  }
}

///|
fn allows_access_permission(
  access : AuthenticatedToken,
  required : String,
) -> Bool {
  let permissions = access.permission
    .split(",")
    .map(value => value.to_owned())
    .collect()
  if required == "read" {
    return permissions.any(permission => {
      ["read", "write", "execute", "merge", "ssh"].contains(permission)
    })
  }
  if required == "write" {
    return permissions.any(permission => {
      ["write", "execute", "merge"].contains(permission)
    })
  }
  permissions.contains(required)
}

///|
async fn touch_access_token(
  tx : @database.DbTransaction,
  access : AuthenticatedToken,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE access_token SET last_used_at = datetime('now') WHERE id = ?",
      params=[access.id],
    ),
  )
}
