///|
const DEVICE_CODE_GRANT_TYPE : String = "urn:ietf:params:oauth:grant-type:device_code"

///|
const DEVICE_CODE_CSRF_SCOPE : String = "device-authorization"

///|
const INVALID_DEVICE_CODE_MSG : String = "Invalid or expired device code. Check the code shown in your terminal."

///|
async fn send_oauth_json(
  res : @moonback.Responder,
  payload : Json,
  status~ : Int32 = 200,
  retry_after? : Int32,
) -> Unit {
  let headers = @moonback.MutHeaders::from({
    "cache-control": "no-store",
    "pragma": "no-cache",
  })
  if retry_after is Some(seconds) {
    headers.set("retry-after", seconds.to_string())
  }
  res.send_json(payload, status~, headers=headers.to_immut())
}

///|
async fn send_oauth_error(
  res : @moonback.Responder,
  code : String,
  description : String,
  status~ : Int32 = 400,
  interval? : Int64,
  retry_after? : Int32,
) -> Unit {
  let fields : Map[String, Json] = {
    "error": Json::string(code),
    "error_description": Json::string(description),
  }
  if interval is Some(seconds) {
    fields["interval"] = Json::number(seconds.to_double())
  }
  send_oauth_json(res, Json::object(fields), status~, retry_after?)
}

///|
fn device_verification_origin(
  req : @moonback.Request,
  configured_origin : String?,
) -> String {
  if configured_origin is Some(origin) && !origin.is_empty() {
    return origin.trim_end(chars="/").to_owned()
  }
  let scheme = if @web_context.request_is_https(req) { "https" } else { "http" }
  // Never trust X-Forwarded-Host; validate Host strictly as an authority.
  if req.headers.get("host") is Some(host) {
    let trimmed = host.trim().to_owned()
    if !trimmed.is_empty() &&
      trimmed.length() <= 255 &&
      trimmed
      .iter()
      .all(ch => {
        ch.is_ascii_alphabetic() ||
        ch.is_ascii_digit() ||
        ".-:[]".contains(ch.to_string())
      }) {
      return "\{scheme}://\{trimmed}"
    }
  }
  "\{scheme}://127.0.0.1"
}

///|
async fn read_oauth_params(
  req : @moonback.Request,
) -> Result[Map[String, String], String] {
  let bytes = FixedArray::make(16385, b'\x00')
  let reader = req.body.reader(no_buffer=true)
  let mut length = 0
  while length < bytes.length() {
    let n = reader.read(bytes, offset=length, max_len=bytes.length() - length)
    if n == 0 {
      break
    }
    length += n
  }
  guard length <= 16384 else { return Err("request body is too large") }
  let text = @utf8.decode(Bytes::from_array(bytes)[:length]) catch {
    @utf8.Malformed::_ => return Err("request body must be valid UTF-8")
  }
  if !req.headers
    .get("content-type")
    .unwrap_or("")
    .trim()
    .to_lower()
    .has_prefix("application/json") {
    return Ok(@web_context.parse_form(text))
  }
  let parsed = @json.parse(text) catch {
    _ => return Err("request body must be a JSON object")
  }
  guard parsed is Object(map) else {
    return Err("request body must be a JSON object")
  }
  let out : Map[String, String] = Map([])
  for key, value in map {
    match value {
      String(s) => out[key] = s
      Number(n, repr~) => out[key] = repr.unwrap_or(n.to_int64().to_string())
      Null => ()
      _ => return Err("invalid field type for \{key}")
    }
  }
  Ok(out)
}

///|
let device_code_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let configured_origin = ctx
    .config()
    .get_custom(@web_context.git_https_origin_key)
    .unwrap_or(None)
  let start_limiter = LoginRateLimiter::new(account_limit=10, ip_limit=10)
  let verify_limiter = LoginRateLimiter::new(account_limit=5, ip_limit=20)
  let configured_human_oidc = ctx
    .config()
    .get_custom(@web_context.human_oidc_signer_key)
    .unwrap_or(None)
  let oidc_holder = HumanOidcHolder::new(configured_human_oidc)
  register_oauth_sso_routes(ctx, assets, pool, configured_origin, oidc_holder)

  ctx.post("/-/oauth/device/code", async fn(req, res) {
    let ip = login_client_ip(req)
    let now = @async.now()
    if start_limiter.retry_after_seconds(ip, "device-start", now)
      is Some(retry_after) {
      return send_oauth_error(
        res,
        "temporarily_unavailable",
        "Too many device authorization requests. Wait and try again.",
        status=429,
        retry_after~,
      )
    }
    start_limiter.record_failure(ip, "device-start", now)
    let params = match read_oauth_params(req) {
      Ok(p) => p
      Err(msg) => return send_oauth_error(res, "invalid_request", msg)
    }
    let client_id = params.get("client_id").unwrap_or("").trim().to_owned()
    let scope = params.get("scope").unwrap_or("").trim().to_owned()
    if client_id.is_empty() {
      return send_oauth_error(res, "invalid_client", "client_id is required")
    }
    if scope.is_empty() {
      return send_oauth_error(res, "invalid_scope", "scope is required")
    }
    let expires_days : Int32? = match params.get("expires_days") {
      None => None
      Some(raw) => {
        let t = raw.trim().to_owned()
        if t.is_empty() {
          None
        } else if t.length() <= 4 && t.iter().all(ch => ch.is_ascii_digit()) {
          Some(
            @string.parse_int(t) catch {
              _ =>
                return send_oauth_error(
                  res, "invalid_request", "expires_days must be a positive integer",
                )
            },
          )
        } else {
          return send_oauth_error(
            res, "invalid_request", "expires_days must be a positive integer",
          )
        }
      }
    }
    match
      @identity.start_device_authorization(
        pool,
        client_id,
        scope,
        device_name?=params.get("device_name"),
        expires_days?,
      ) {
      Ok(s) => {
        let uri = "\{device_verification_origin(req, configured_origin)}/-/device"
        send_oauth_json(
          res,
          Json::object({
            "device_code": Json::string(s.device_code),
            "user_code": Json::string(s.user_code),
            "verification_uri": Json::string(uri),
            "verification_uri_complete": Json::string(
              "\{uri}?user_code=\{s.user_code}",
            ),
            "expires_in": Json::number(s.expires_in.to_double()),
            "interval": Json::number(s.interval.to_double()),
          }),
        )
      }
      Err(e) =>
        send_oauth_error(
          res,
          e.code,
          e.description,
          status=e.status,
          interval?=e.interval,
        )
    }
  })

  ctx.post("/-/oauth/token", async fn(req, res) {
    let params = match read_oauth_params(req) {
      Ok(p) => p
      Err(msg) => return send_oauth_error(res, "invalid_request", msg)
    }
    let grant_type = params.get("grant_type").unwrap_or("").trim().to_owned()
    if grant_type == OAUTH_AUTH_CODE_GRANT_TYPE {
      return handle_authorization_code_token(
        pool, oidc_holder, req, res, configured_origin, params,
      )
    }
    if grant_type != DEVICE_CODE_GRANT_TYPE {
      return send_oauth_error(
        res,
        "unsupported_grant_type",
        "grant_type must be \{DEVICE_CODE_GRANT_TYPE} or \{OAUTH_AUTH_CODE_GRANT_TYPE}",
      )
    }
    let client_id = params.get("client_id").unwrap_or("").trim().to_owned()
    let device_code = params.get("device_code").unwrap_or("").trim().to_owned()
    if client_id.is_empty() || device_code.is_empty() {
      return send_oauth_error(
        res, "invalid_request", "client_id and device_code are required",
      )
    }
    match @identity.poll_device_token(pool, client_id, device_code) {
      Ok(t) =>
        send_oauth_json(
          res,
          Json::object({
            "access_token": Json::string(t.access_token),
            "token_type": Json::string("Bearer"),
            "expires_in": Json::number(t.expires_in.to_double()),
            "scope": Json::string(t.scope),
          }),
        )
      Err(e) =>
        send_oauth_error(
          res,
          e.code,
          e.description,
          status=e.status,
          interval?=e.interval,
        )
    }
  })

  ctx.get("/-/device", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let csrf = @web_context.request_form_token(req, DEVICE_CODE_CSRF_SCOPE)
    // GET only prefills the input box and NEVER approves or mutates state.
    let prefill = req
      .query()
      .get("user_code")
      .bind(raw => @identity.normalize_user_code(raw))
      .unwrap_or("")
    res.send_html(
      render_device_code_entry(assets, actor, csrf, prefill, None),
      headers=@web_context.private_page_headers(),
    )
  })

  ctx.post("/-/device", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let form = @web_context.protected_form(req, DEVICE_CODE_CSRF_SCOPE)
    let csrf = @web_context.request_form_token(req, DEVICE_CODE_CSRF_SCOPE)
    let raw_code = form.get("user_code").unwrap_or("").trim().to_owned()
    let action = form.get("action").unwrap_or("lookup").trim().to_owned()
    let ip = login_client_ip(req)
    let key = actor.id.0.to_string()
    let now = @async.now()
    let headers = @web_context.private_page_headers()
    let fail_entry = async fn(code : String, msg : String, status : Int32) {
      res.send_html(
        render_device_code_entry(assets, actor, csrf, code, Some(msg)),
        status~,
        headers~,
      )
    }
    if verify_limiter.retry_after_seconds(ip, key, now) is Some(wait) {
      let unit = if wait <= 1 { "1 second" } else { "\{wait} seconds" }
      return res.send_html(
        render_device_code_entry(
          assets,
          actor,
          csrf,
          raw_code,
          Some(
            "Too many invalid device code attempts. Wait \{unit} and try again.",
          ),
        ),
        status=429,
        headers=login_rate_limit_headers(wait),
      )
    }
    guard @identity.normalize_user_code(raw_code) is Some(code) else {
      verify_limiter.record_failure(ip, key, now)
      return fail_entry(raw_code, INVALID_DEVICE_CODE_MSG, 400)
    }
    match action {
      "lookup" =>
        match @identity.lookup_pending_device_authorization(pool, code) {
          Some(pending) => {
            verify_limiter.record_success(ip, key)
            res.send_html(
              render_device_code_confirm(
                assets,
                actor,
                csrf,
                code,
                pending,
                None,
              ),
              headers~,
            )
          }
          None => {
            verify_limiter.record_failure(ip, key, now)
            fail_entry(code, INVALID_DEVICE_CODE_MSG, 400)
          }
        }
      "approve" =>
        match
          @identity.decide_device_authorization(pool, actor, code, approve=true) {
          Approved => {
            verify_limiter.record_success(ip, key)
            res.send_html(
              render_device_code_done(assets, actor, approved=true),
              headers~,
            )
          }
          TokenQuotaExceeded => {
            let msg = "You already have 20 active access tokens. Revoke an existing token in Account > Access tokens before approving this device."
            match @identity.lookup_pending_device_authorization(pool, code) {
              Some(p) =>
                res.send_html(
                  render_device_code_confirm(
                    assets,
                    actor,
                    csrf,
                    code,
                    p,
                    Some(msg),
                  ),
                  status=400,
                  headers~,
                )
              None => fail_entry(code, msg, 400)
            }
          }
          InactiveAccount =>
            fail_entry(
              code, "An active account is required to authorize a device.", 403,
            )
          _ => {
            verify_limiter.record_failure(ip, key, now)
            fail_entry(code, INVALID_DEVICE_CODE_MSG, 400)
          }
        }
      "deny" =>
        match
          @identity.decide_device_authorization(
            pool,
            actor,
            code,
            approve=false,
          ) {
          Denied => {
            verify_limiter.record_success(ip, key)
            res.send_html(
              render_device_code_done(assets, actor, approved=false),
              headers~,
            )
          }
          _ => {
            verify_limiter.record_failure(ip, key, now)
            fail_entry(code, INVALID_DEVICE_CODE_MSG, 400)
          }
        }
      _ => fail_entry(code, "Unsupported action.", 400)
    }
  })
})
