///|
const CROCKFORD_BASE32 : String = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

///|
pub(all) struct DeviceOAuthError {
  status : Int32
  code : String
  description : String
  interval : Int64?
}

///|
pub(all) struct DeviceAuthorizationStart {
  device_code : String
  user_code : String
  scope : String
  expires_in : Int64
  interval : Int64
}

///|
pub(all) struct DeviceAuthorizationPending {
  client_id : String
  client_name : String
  device_name : String
  permissions : TokenPermissions
  expires_days : Int32
}

///|
pub(all) struct DeviceIssuedToken {
  access_token : String
  expires_in : Int64
  scope : String
}

///|
#derive(Eq, Debug)
pub(all) enum DeviceDecisionResult {
  Approved
  Denied
  NotFoundOrExpired
  InactiveAccount
  TokenQuotaExceeded
}

///|
fn oauth_err(
  code : String,
  description : String,
  status~ : Int32 = 400,
  interval? : Int64,
) -> DeviceOAuthError {
  { status, code, description, interval, }
}

///|
fn parse_oauth_scopes(raw : String) -> TokenPermissions? {
  let trimmed = raw.trim().to_owned()
  guard !trimmed.is_empty() && trimmed.length() <= 128 else { return None }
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
  let seen : Array[String] = []
  let ordered = Permission::ordered()
  for token in tokens {
    guard !seen.contains(token) && ordered.any(p => p.key() == token) else {
      return None
    }
    seen.push(token)
  }
  TokenPermissions::parse(
    ordered.filter(p => seen.contains(p.key())).map(p => p.key()).join(","),
  )
}

///|
fn sanitize_device_name(raw : String?) -> String {
  guard raw is Some(value) else { return "MoonHub CLI" }
  let out = StringBuilder()
  let mut count = 0
  let mut prev_space = true
  for ch in value.iter() {
    let code = ch.to_int()
    if code > 32 && code < 127 {
      if count >= 64 {
        break
      }
      out.write_char(ch)
      count += 1
      prev_space = false
    } else if !prev_space && count < 64 {
      out.write_char(' ')
      count += 1
      prev_space = true
    }
  }
  let cleaned = out.to_string().trim().to_owned()
  if cleaned.is_empty() {
    "MoonHub CLI"
  } else {
    cleaned
  }
}

///|
fn generate_user_code() -> String {
  let bytes = @env.rand(8).unwrap()
  let out = StringBuilder()
  for i in 0..<8 {
    if i == 4 {
      out.write_char('-')
    }
    let ch = CROCKFORD_BASE32[bytes[i].to_int() & 31].to_int().unsafe_to_char()
    out.write_char(ch)
  }
  out.to_string()
}

///|
/// Normalize a Crockford Base32 user code into `XXXX-XXXX`, stripping spaces
/// and hyphens and rejecting invalid/ambiguous characters (I, L, O, U).
pub fn normalize_user_code(raw : String) -> String? {
  let out = StringBuilder()
  let mut count = 0
  for ch in raw.iter() {
    if ch == '-' || ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
      continue
    }
    let upper = if ch >= 'a' && ch <= 'z' {
      (ch.to_int() - 32).unsafe_to_char()
    } else {
      ch
    }
    guard CROCKFORD_BASE32.contains(upper.to_string()) && count < 8 else {
      return None
    }
    if count == 4 {
      out.write_char('-')
    }
    out.write_char(upper)
    count += 1
  }
  if count == 8 {
    Some(out.to_string())
  } else {
    None
  }
}

///|
pub fn hash_device_code(device_code : String) -> String {
  hash_token("device_code:" + device_code)
}

///|
pub async fn start_device_authorization(
  pool : @database.Database,
  client_id : String,
  scope : String,
  device_name? : String,
  expires_days? : Int32,
) -> Result[DeviceAuthorizationStart, DeviceOAuthError] {
  let client_id = client_id.trim().to_owned()
  guard !client_id.is_empty() && client_id.length() <= 64 else {
    return Err(oauth_err("invalid_client", "unknown or disabled OAuth client"))
  }
  let days = expires_days.unwrap_or(30)
  guard days >= 1 && days <= 90 else {
    return Err(
      oauth_err("invalid_request", "expires_days must be between 1 and 90"),
    )
  }
  guard parse_oauth_scopes(scope) is Some(permissions) else {
    return Err(
      oauth_err("invalid_scope", "requested scope is empty or invalid"),
    )
  }
  let safe_name = sanitize_device_name(device_name)
  for attempt = 0; attempt < 3; attempt = attempt + 1 {
    let device_code = random_hex(32)
    let user_code = generate_user_code()
    let outcome : Result[
      Result[DeviceAuthorizationStart, DeviceOAuthError],
      Error,
    ] = Ok(
      pool.with_transaction(tx => {
        guard @queries.find_oauth_client(tx, client_id) is Some(c) && c.enabled else {
          return Err(
            oauth_err("invalid_client", "unknown or disabled OAuth client"),
          )
        }
        guard c.allowed_grants.split(",").any(g => g == "device_code") else {
          return Err(
            oauth_err(
              "unauthorized_client", "client is not allowed to use device_code grant",
            ),
          )
        }
        guard TokenPermissions::parse(c.max_scopes) is Some(max_s) else {
          return Err(
            oauth_err("invalid_scope", "requested scope exceeds client limit"),
          )
        }
        let allowed = max_s.selected().collect()
        guard permissions.selected().all(p => allowed.contains(p)) else {
          return Err(
            oauth_err("invalid_scope", "requested scope exceeds client limit"),
          )
        }
        ignore(@queries.delete_expired_device_codes(tx))
        guard @queries.count_pending_device_codes(tx) < 4096L else {
          return Err(
            oauth_err(
              "temporarily_unavailable",
              "too many pending device authorizations; try again later",
              status=503,
            ),
          )
        }
        ignore(
          @queries.insert_device_code(
            tx,
            client_id,
            hash_device_code(device_code),
            hash_token("device_user_code:" + user_code),
            safe_name,
            permissions.encode(),
            days.to_int64(),
          ),
        )
        Ok({
          device_code,
          user_code,
          scope: permissions.selected().map(p => p.key()).join(" "),
          expires_in: 600L,
          interval: 5L,
        })
      }),
    ) catch {
      err => Err(err)
    }
    match outcome {
      Ok(res) => return res
      Err(err) if attempt < 2 && @database.write_failure(err) is UniqueConflict =>
        continue
      Err(err) => raise err
    }
  }
  Err(
    oauth_err(
      "temporarily_unavailable",
      "failed to allocate unique device code",
      status=503,
    ),
  )
}

///|
pub async fn lookup_pending_device_authorization(
  pool : @database.Database,
  raw_user_code : String,
) -> DeviceAuthorizationPending? {
  guard normalize_user_code(raw_user_code) is Some(code) else { return None }
  pool.with_read_snapshot(reader => {
    let hash = hash_token("device_user_code:" + code)
    guard @queries.find_pending_device_code_by_user_code(reader, hash)
      is Some(r) &&
      TokenPermissions::parse(r.scope) is Some(permissions) else {
      return None
    }
    Some({
      client_id: r.client_id,
      client_name: r.client_name,
      device_name: r.device_name,
      permissions,
      expires_days: r.expires_days.to_int(),
    })
  })
}

///|
pub async fn decide_device_authorization(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  raw_user_code : String,
  approve~ : Bool,
) -> DeviceDecisionResult {
  guard normalize_user_code(raw_user_code) is Some(code) else {
    return NotFoundOrExpired
  }
  let hash = hash_token("device_user_code:" + code)
  pool.with_transaction(tx => {
    guard @queries.is_active(tx, actor.id) else { return InactiveAccount }
    if approve {
      tx.lock(AccessTokenQuota(actor.id.0))
      guard @queries.count_active_tokens(tx, actor.id) < 20L else {
        return TokenQuotaExceeded
      }
      if @queries.decide_pending_device_code(tx, hash, Some(actor.id)) == 1 {
        Approved
      } else {
        NotFoundOrExpired
      }
    } else if @queries.decide_pending_device_code(tx, hash, None) == 1 {
      Denied
    } else {
      NotFoundOrExpired
    }
  })
}

///|
pub async fn poll_device_token(
  pool : @database.Database,
  client_id : String,
  device_code : String,
  now_ms? : Int64,
) -> Result[DeviceIssuedToken, DeviceOAuthError] {
  let client_id = client_id.trim().to_owned()
  guard !client_id.is_empty() && client_id.length() <= 64 else {
    return Err(
      oauth_err("invalid_client", "unknown or mismatched OAuth client"),
    )
  }
  guard !device_code.is_empty() && device_code.length() <= 128 else {
    return Err(oauth_err("invalid_request", "missing or malformed device_code"))
  }
  let code_hash = hash_device_code(device_code)
  let expired_err = oauth_err(
    "expired_token", "The device code has expired or is no longer valid.",
  )
  pool.with_transaction(tx => {
    guard @queries.find_oauth_client(tx, client_id) is Some(c) &&
      c.enabled &&
      c.allowed_grants.split(",").any(g => g == "device_code") else {
      return Err(
        oauth_err("invalid_client", "unknown or mismatched OAuth client"),
      )
    }
    guard @queries.lock_device_code_for_poll(tx, code_hash, now_ms) is Some(row) else {
      return Err(expired_err)
    }
    guard row.client_id == client_id else {
      return Err(
        oauth_err("invalid_client", "unknown or mismatched OAuth client"),
      )
    }
    if row.expired || row.status == "redeemed" {
      return Err(expired_err)
    }
    if row.status == "denied" {
      return Err(
        oauth_err("access_denied", "The authorization request was denied."),
      )
    }
    if row.status == "pending" {
      if row.last_polled_at > 0L &&
        row.now_ms - row.last_polled_at < row.interval_seconds * 1000L {
        let bumped = row.interval_seconds + 5L
        let next = if bumped > 60L { 60L } else { bumped }
        ignore(@queries.update_device_code_poll(tx, row.id, next, row.now_ms))
        return Err(
          oauth_err(
            "slow_down",
            "Polling too frequently; wait before retrying.",
            interval=next,
          ),
        )
      }
      ignore(
        @queries.update_device_code_poll(
          tx,
          row.id,
          row.interval_seconds,
          row.now_ms,
        ),
      )
      return Err(
        oauth_err(
          "authorization_pending", "The authorization request is still pending.",
        ),
      )
    }
    guard row.status == "approved" &&
      row.user_id is Some(uid) &&
      TokenPermissions::parse(row.scope) is Some(perms) else {
      return Err(expired_err)
    }
    guard @queries.is_active(tx, uid) else {
      return Err(
        oauth_err("access_denied", "The authorization request was denied."),
      )
    }
    tx.lock(AccessTokenQuota(uid.0))
    guard @queries.count_active_tokens(tx, uid) < 20L else {
      return Err(
        oauth_err(
          "access_denied", "Active access token limit reached; revoke an existing token in Account > Access tokens and try again.",
        ),
      )
    }
    guard @queries.redeem_device_code(tx, row.id) == 1 else {
      return Err(expired_err)
    }
    let token = "mh_" + random_hex(32)
    let raw_name = if row.device_name == row.client_name {
      row.client_name
    } else {
      "\{row.client_name} (\{row.device_name})"
    }
    let name = if raw_name.length() <= 100 {
      raw_name
    } else {
      raw_name[:100].to_owned().trim().to_owned()
    }
    ignore(
      @queries.insert_token(
        tx,
        uid,
        name,
        hash_token(token),
        perms,
        row.expires_days,
      ),
    )
    Ok({
      access_token: token,
      expires_in: row.expires_days * 86400L,
      scope: perms.selected().map(p => p.key()).join(" "),
    })
  })
}

///|
pub async fn cleanup_expired_device_codes(pool : @database.Database) -> Int32 {
  pool.with_transaction(tx => @queries.delete_expired_device_codes(tx))
}
