///|
const LOGIN_RATE_LIMIT_WINDOW_MS : Int64 = 60000L

///|
const LOGIN_ACCOUNT_FAILURE_LIMIT : Int32 = 5

///|
const LOGIN_IP_FAILURE_LIMIT : Int32 = 20

///|
const LOGIN_RATE_LIMIT_MAX_BUCKETS : Int32 = 4096

///|
const LOGIN_RATE_LIMIT_MAX_KEY_LEN : Int32 = 160

///|
priv struct FailureWindow {
  started_at : Int64
  failures : Int32
}

///|
priv struct LoginRateLimiter {
  window_ms : Int64
  account_limit : Int32
  ip_limit : Int32
  max_buckets : Int32
  account_buckets : Map[String, FailureWindow]
  ip_buckets : Map[String, FailureWindow]
}

///|
fn LoginRateLimiter::new(
  window_ms~ : Int64 = LOGIN_RATE_LIMIT_WINDOW_MS,
  account_limit~ : Int32 = LOGIN_ACCOUNT_FAILURE_LIMIT,
  ip_limit~ : Int32 = LOGIN_IP_FAILURE_LIMIT,
  max_buckets~ : Int32 = LOGIN_RATE_LIMIT_MAX_BUCKETS,
) -> LoginRateLimiter {
  {
    window_ms,
    account_limit,
    ip_limit,
    max_buckets,
    account_buckets: Map([]),
    ip_buckets: Map([]),
  }
}

///|
fn normalize_login_key(raw : String) -> String {
  let trimmed = raw.trim().to_lower()
  if trimmed.length() > LOGIN_RATE_LIMIT_MAX_KEY_LEN {
    "__oversized__"
  } else {
    trimmed.to_owned()
  }
}

///|
fn login_client_ip(req : @moonback.Request) -> String {
  match req.ip() {
    Some(ip) => {
      let normalized = normalize_login_key(ip.to_owned())
      if normalized.is_empty() {
        "unknown"
      } else {
        normalized
      }
    }
    None => "unknown"
  }
}

///|
fn account_bucket_key(client_ip : String, identifier : String) -> String {
  let ip = normalize_login_key(client_ip)
  let account = normalize_login_key(identifier)
  "\{ip.length()}:\{ip}:\{account}"
}

///|
fn bucket_retry_after_seconds(
  buckets : Map[String, FailureWindow],
  key : String,
  limit : Int32,
  window_ms : Int64,
  now : Int64,
) -> Int32? {
  guard buckets.get(key) is Some(entry) else { return None }
  let elapsed = now - entry.started_at
  if elapsed >= window_ms {
    buckets.remove(key)
    return None
  }
  if entry.failures < limit {
    return None
  }
  let remaining_ms = if elapsed < 0L { window_ms } else { window_ms - elapsed }
  let seconds = ((remaining_ms + 999L) / 1000L).to_int()
  Some(if seconds < 1 { 1 } else { seconds })
}

///|
fn prune_failure_buckets(
  buckets : Map[String, FailureWindow],
  limit : Int32,
  window_ms : Int64,
  max_buckets : Int32,
  now : Int64,
) -> Unit {
  if buckets.length() < max_buckets {
    return
  }
  let expired : Array[String] = []
  for key, entry in buckets {
    if now - entry.started_at >= window_ms {
      expired.push(key)
    }
  }
  for key in expired {
    buckets.remove(key)
  }
  if buckets.length() < max_buckets {
    return
  }
  let mut evict_key : String? = None
  let mut oldest_key : String? = None
  for key, entry in buckets {
    if oldest_key is None {
      oldest_key = Some(key)
    }
    if entry.failures < limit {
      evict_key = Some(key)
      break
    }
  }
  match evict_key {
    Some(key) => buckets.remove(key)
    None => if oldest_key is Some(key) { buckets.remove(key) }
  }
}

///|
fn record_bucket_failure(
  buckets : Map[String, FailureWindow],
  key : String,
  limit : Int32,
  window_ms : Int64,
  max_buckets : Int32,
  now : Int64,
) -> Unit {
  if buckets.get(key) is Some(entry) {
    if now - entry.started_at < window_ms {
      buckets[key] = {
        started_at: entry.started_at,
        failures: entry.failures + 1,
      }
      return
    }
    buckets[key] = { started_at: now, failures: 1, }
    return
  }
  prune_failure_buckets(buckets, limit, window_ms, max_buckets, now)
  buckets[key] = { started_at: now, failures: 1, }
}

///|
fn LoginRateLimiter::retry_after_seconds(
  self : LoginRateLimiter,
  client_ip : String,
  identifier : String,
  now : Int64,
) -> Int32? {
  let account_key = account_bucket_key(client_ip, identifier)
  let ip_key = normalize_login_key(client_ip)
  let account_wait = bucket_retry_after_seconds(
    self.account_buckets,
    account_key,
    self.account_limit,
    self.window_ms,
    now,
  )
  let ip_wait = bucket_retry_after_seconds(
    self.ip_buckets,
    ip_key,
    self.ip_limit,
    self.window_ms,
    now,
  )
  match (account_wait, ip_wait) {
    (Some(a), Some(b)) => Some(if a >= b { a } else { b })
    (Some(a), None) => Some(a)
    (None, Some(b)) => Some(b)
    (None, None) => None
  }
}

///|
fn LoginRateLimiter::record_failure(
  self : LoginRateLimiter,
  client_ip : String,
  identifier : String,
  now : Int64,
) -> Unit {
  let account_key = account_bucket_key(client_ip, identifier)
  let ip_key = normalize_login_key(client_ip)
  record_bucket_failure(
    self.account_buckets,
    account_key,
    self.account_limit,
    self.window_ms,
    self.max_buckets,
    now,
  )
  record_bucket_failure(
    self.ip_buckets,
    ip_key,
    self.ip_limit,
    self.window_ms,
    self.max_buckets,
    now,
  )
}

///|
fn LoginRateLimiter::record_success(
  self : LoginRateLimiter,
  client_ip : String,
  identifier : String,
) -> Unit {
  // Clear only the per-(ip, account) failure bucket so a valid sign-in resets
  // prior typos without letting an attacker clear an IP-level stuffing window.
  self.account_buckets.remove(account_bucket_key(client_ip, identifier))
}

///|
fn login_rate_limit_message(retry_after : Int32) -> String {
  if retry_after <= 1 {
    "Too many failed sign-in attempts. Wait 1 second and try again."
  } else {
    "Too many failed sign-in attempts. Wait \{retry_after} seconds and try again."
  }
}

///|
fn login_rate_limit_headers(retry_after : Int32) -> @moonback.Headers {
  let headers = @web_context.private_page_headers().to_mut()
  headers.set("Retry-After", retry_after.to_string())
  headers.to_immut()
}
