///|
const DEVICE_GRANT_TYPE : String = "urn:ietf:params:oauth:grant-type:device_code"

///|
fn has_device_login_options(options : @argparse.Matches) -> Bool {
  option(options, "scopes") is Some(_) ||
  option(options, "expires-days") is Some(_) ||
  option(options, "device-name") is Some(_)
}

///|
fn should_use_device_login(options : @argparse.Matches) -> Bool {
  option(options, "token-file") is None &&
  !(@env.get_env_var("MOONHUB_TOKEN").filter(v => !v.is_empty()) is Some(_) &&
  !has_device_login_options(options))
}

///|
fn parse_cli_device_scopes(raw : String?) -> String raise CliError {
  guard raw is Some(text) else { return "read write" }
  let trimmed = text.trim().to_owned()
  let err = Invalid(
    "--scopes must list unique permissions from: read, write, execute, merge, ssh",
  )
  guard !trimmed.is_empty() else { raise err }
  let tokens = if trimmed.contains(",") {
    let parts = trimmed.split(",").map(s => s.trim().to_owned()).collect()
    guard !parts.any(p => p.is_empty() || p.contains(" ")) else { raise err }
    parts
  } else {
    trimmed
    .split(" ")
    .filter(s => !s.is_empty())
    .map(s => s.to_owned())
    .collect()
  }
  let allowed = ["read", "write", "execute", "merge", "ssh"]
  let seen : Array[String] = []
  for token in tokens {
    guard allowed.contains(token) && !seen.contains(token) else { raise err }
    seen.push(token)
  }
  allowed.filter(p => seen.contains(p)).join(" ")
}

///|
fn parse_cli_expires_days(raw : String?) -> Int32 raise CliError {
  guard raw is Some(text) else { return 30 }
  let err = Invalid("--expires-days must be between 1 and 90")
  let value = @string.parse_int(decimal(text.trim().to_owned())) catch {
    _ => raise err
  }
  guard value >= 1 && value <= 90 else { raise err }
  value
}

///|
fn sanitize_cli_device_name(raw : String) -> String {
  let out = StringBuilder()
  let mut count = 0
  let mut prev_space = true
  for ch in raw.iter() {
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
    "moonhub-cli"
  } else {
    cleaned
  }
}

///|
fn validate_device_verification_uri(
  server : String,
  uri : String,
) -> String raise CliError {
  guard uri.has_prefix(server + "/") &&
    !uri.iter().any(ch => ch.to_int() <= 32 || ch.to_int() >= 127) else {
    raise InvalidResponse
  }
  uri
}

///|
fn oauth_err_fields(body : Json) -> (String, String, Int32) {
  let code = match body {
    { "error": String(c), .. } if !c.is_empty() => c
    _ => "invalid_request"
  }
  let desc = match body {
    { "error_description": String(d), .. } if !d.is_empty() => d
    _ => code
  }
  let interval = match body {
    { "interval": Number(n, ..), .. } => n.to_int()
    _ => 0
  }
  (code, desc, interval)
}

///|
async fn poll_device_authorization(
  poll : async () -> (Int32, Json),
  sleep_ms : async (Int32) -> Unit,
  initial_interval_seconds : Int32,
  expires_in_seconds : Int32,
) -> String {
  let mut interval_ms = (if initial_interval_seconds < 1 {
      1
    } else if initial_interval_seconds > 60 {
      60
    } else {
      initial_interval_seconds
    }) *
    1000
  let timeout_ms = (if expires_in_seconds < 1 {
      1
    } else if expires_in_seconds > 900 {
      900
    } else {
      expires_in_seconds
    }) *
    1000
  @async.with_timeout(
    timeout_ms,
    () => {
      while true {
        sleep_ms(interval_ms)
        let (status, body) = poll()
        if status >= 200 && status < 300 {
          guard body is { "access_token": String(token), .. } else {
            raise InvalidResponse
          }
          check_token(token)
          return token
        }
        let (code, desc, suggested) = oauth_err_fields(body)
        if status == 400 && code == "authorization_pending" {
          continue
        }
        if status == 400 && code == "slow_down" {
          let next = if suggested * 1000 > interval_ms + 5000 {
            suggested * 1000
          } else {
            interval_ms + 5000
          }
          interval_ms = if next > 60000 { 60000 } else { next }
          continue
        }
        if status == 400 && code == "access_denied" {
          raise Rejected(
            400, "access_denied", "Device authorization was denied in the browser.",
          )
        }
        if status == 400 && code == "expired_token" {
          raise Rejected(
            400, "expired_token", "Device authorization code expired. Run moonhub auth login again.",
          )
        }
        raise Rejected(status, code, desc)
      }
      raise InvalidResponse
    },
    error=WatchTimedOut,
  )
}

///|
async fn device_code_login(
  options : @argparse.Matches,
  allow_http : Bool,
) -> (String, String) {
  let configured = match option(options, "server") {
    Some(value) => value
    None =>
      match read_credentials() {
        Some((saved_server, _)) => saved_server
        None =>
          raise Invalid(
            "No MoonHub server configured.\n\n" +
            setup_instructions("https://your-moonhub-server"),
          )
      }
  }
  let server = validate_server(configured, allow_http)
  let scope = parse_cli_device_scopes(option(options, "scopes"))
  let expires_days = parse_cli_expires_days(option(options, "expires-days"))
  let raw_device = option(options, "device-name").unwrap_or(
    @env.get_env_var("HOSTNAME")
    .filter(v => !v.trim().is_empty())
    .unwrap_or(@env.get_env_var("COMPUTERNAME").unwrap_or("")),
  )
  let (start_status, start_body) = request_oauth_json(
    server,
    "/-/oauth/device/code",
    Json::object({
      "client_id": Json::string("moonhub-cli"),
      "scope": Json::string(scope),
      "device_name": Json::string(sanitize_cli_device_name(raw_device)),
      "expires_days": Json::number(expires_days.to_double()),
    }),
    allow_http~,
  )
  guard start_status >= 200 && start_status < 300 else {
    let (code, desc, _) = oauth_err_fields(start_body)
    raise Rejected(start_status, code, desc)
  }
  guard start_body
    is {
      "device_code": String(device_code),
      "user_code": String(user_code),
      "verification_uri": String(raw_uri),
      ..
    } &&
    !device_code.is_empty() &&
    !user_code.is_empty() else {
    raise InvalidResponse
  }
  let uri = validate_device_verification_uri(server, raw_uri)
  let direct = match start_body {
    { "verification_uri_complete": String(c), .. } if !c.is_empty() =>
      "Direct link: \{terminal_text(validate_device_verification_uri(server, c))}\n"
    _ => ""
  }
  let notice = "Open this URL in your browser to sign in:\n  \{terminal_text(uri)}\nEnter code: \{terminal_text(user_code)}\n\{direct}Requested permissions: \{scope} (expires in \{expires_days} days)\nWaiting for browser approval...\n"
  if options.flags.get("json").unwrap_or(false) {
    @stdio.stderr.text.write(notice)
  } else {
    @stdio.stdout.text.write(notice)
  }
  let interval = match start_body {
    { "interval": Number(n, ..), .. } if n.to_int() > 0 => n.to_int()
    _ => 5
  }
  let expires_in = match start_body {
    { "expires_in": Number(n, ..), .. } if n.to_int() > 0 => n.to_int()
    _ => 600
  }
  let token = poll_device_authorization(
    () => {
      request_oauth_json(
        server,
        "/-/oauth/token",
        Json::object({
          "grant_type": Json::string(DEVICE_GRANT_TYPE),
          "client_id": Json::string("moonhub-cli"),
          "device_code": Json::string(device_code),
        }),
        allow_http~,
      )
    },
    ms => @async.sleep(ms),
    interval,
    expires_in,
  )
  (server, token)
}
