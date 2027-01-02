///|
const OAUTH_AUTH_CODE_GRANT_TYPE : String = "authorization_code"

///|
const OAUTH_AUTHORIZE_CSRF_SCOPE : String = "oauth-authorization"

///|
priv struct HumanOidcHolder {
  mut signer : @identity.HumanOidcSigner?
  init_lock : @async.Semaphore
}

///|
fn HumanOidcHolder::new(
  configured : @identity.HumanOidcSigner?,
) -> HumanOidcHolder {
  { signer: configured, init_lock: @async.Semaphore(1), }
}

///|
async fn HumanOidcHolder::get(
  self : HumanOidcHolder,
) -> @identity.HumanOidcSigner {
  if self.signer is Some(s) {
    return s
  }
  self.init_lock.acquire()
  defer self.init_lock.release()
  if self.signer is Some(s) {
    return s
  }
  let created = @identity.HumanOidcSigner::ephemeral()
  self.signer = Some(created)
  created
}

///|
fn decode_base64_ascii(input : String) -> String? {
  let clean = input.trim().to_owned()
  let bytes : Array[Byte] = []
  let mut buf = 0
  let mut bits = 0
  for ch in clean {
    if ch == '=' {
      break
    }
    let val = if ch >= 'A' && ch <= 'Z' {
      ch.to_int() - 'A'.to_int()
    } else if ch >= 'a' && ch <= 'z' {
      ch.to_int() - 'a'.to_int() + 26
    } else if ch >= '0' && ch <= '9' {
      ch.to_int() - '0'.to_int() + 52
    } else if ch == '+' {
      62
    } else if ch == '/' {
      63
    } else {
      return None
    }
    buf = (buf << 6) | val
    bits += 6
    if bits >= 8 {
      bits -= 8
      bytes.push(((buf >> bits) & 0xFF).to_byte())
    }
  }
  let decoded = @utf8.decode(Bytes::from_array(bytes)) catch {
    _ => return None
  }
  Some(decoded)
}

///|
fn extract_basic_client_auth(req : @moonback.Request) -> (String, String)? {
  guard req.headers.get("authorization") is Some(header) else { return None }
  guard header.split_once(" ") is Some((scheme, payload)) &&
    scheme.to_lower() == "basic" else {
    return None
  }
  guard decode_base64_ascii(payload.to_owned()) is Some(creds) else {
    return None
  }
  guard creds.split_once(":") is Some((cid, secret)) else { return None }
  Some((cid.to_owned(), secret.to_owned()))
}

///|
fn extract_oauth_bearer(req : @moonback.Request) -> String? {
  let headers = req.headers.get_all("authorization")
  guard headers.length() == 1 else { return None }
  guard headers[0].split_once(" ") is Some((scheme, token)) &&
    scheme.to_lower() == "bearer" else {
    return None
  }
  let trimmed = token.trim().to_owned()
  if trimmed.is_empty() {
    None
  } else {
    Some(trimmed)
  }
}

///|
fn oauth_redirect_csp_origin(uri : String) -> String? {
  guard @identity.valid_oauth_redirect_uri(uri) else { return None }
  guard !uri
    .iter()
    .any(ch => ch == ';' || ch == ',' || ch == '\'' || ch == '"' || ch == '@') else {
    return None
  }
  let scheme_len = if uri.has_prefix("https://") {
    8
  } else if uri.has_prefix("http://") {
    7
  } else {
    return None
  }
  let mut end = uri.length()
  for i in scheme_len..<uri.length() {
    let ch = uri[i].to_int()
    if ch == '/'.to_int() || ch == '?'.to_int() || ch == '#'.to_int() {
      end = i
      break
    }
  }
  guard end > scheme_len else { return None }
  Some(uri[:end].to_owned())
}

///|
fn oauth_redirect_with_params(
  redirect_uri : String,
  pairs : Array[(String, String)],
) -> String {
  let sep = if redirect_uri.contains("?") { "&" } else { "?" }
  let encoded = pairs
    .map(p => "\{p.0}=\{@web_context.url_escape_path(p.1)}")
    .join("&")
  "\{redirect_uri}\{sep}\{encoded}"
}

///|
fn render_oauth_authorize_error(
  assets : Map[String, String],
  actor : @domain.CurrentUser?,
  message : String,
) -> @moonback.Html {
  @web_ui.layout(
    "OAuth authorization error",
    assets,
    Html(b => {
      b <+
        "<section class=\"auth-card\"><h1>Authorization request rejected</h1><p class=\"flash-error\" role=\"alert\">\{message}</p><p class=\"muted\">No redirect was performed because the client or redirect URI could not be verified.</p></section>"
    }),
    body_class="auth-main",
    current_user=actor,
  )
}

///|
fn render_oauth_authorize_consent(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  csrf : String,
  challenge : @identity.OAuthAuthorizeChallenge,
) -> @moonback.Html {
  let high_risk = match challenge.api_permissions {
    Some(perms) =>
      perms.allows("write") ||
      perms.allows("execute") ||
      perms.allows("merge") ||
      perms.allows("ssh")
    None => false
  }
  device_page_layout(
    "Authorize \{challenge.client_name}",
    assets,
    actor,
    Html(b => {
      b <+
        "<section class=\"auth-card\"><h1>Authorize \{challenge.client_name}</h1><p>Signed in as <strong>\{actor.name_key}</strong>. The application <strong>\{challenge.client_name}</strong> (<code>\{challenge.client_id}</code>) is requesting access and will redirect to <code>\{challenge.redirect_uri}</code>.</p>"
      if high_risk {
        b <+
          "<p class=\"flash-error\" role=\"alert\">This application is requesting elevated repository permissions beyond read-only identity.</p>"
      }
      b <+ "<h2>Requested permissions</h2><ul>"
      for s in challenge.identity_scopes {
        let desc = match s {
          "openid" =>
            "openid — verify your MoonHub account identity (ID token)"
          "profile" => "profile — read your username and display name"
          "teams:read" =>
            "teams:read — read your organization and team memberships and roles"
          "cas:read" =>
            "cas:read — read organization-scoped CAS attachments and blobs"
          "cas:write" =>
            "cas:write — upload and manage organization-scoped CAS attachments and blobs"
          _ => s
        }
        b <+ "<li>\{desc}</li>"
      }
      if challenge.api_permissions is Some(perms) {
        for tok in perms.encode().split(",") {
          b <+ "<li>API scope: <code>\{tok.to_owned()}</code></li>"
        }
      }
      b <+
        "</ul><form method=\"post\" action=\"/-/oauth/authorize\" data-native-navigation><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"response_type\" value=\"code\"><input type=\"hidden\" name=\"client_id\" value=\"\{challenge.client_id}\"><input type=\"hidden\" name=\"redirect_uri\" value=\"\{challenge.redirect_uri}\"><input type=\"hidden\" name=\"scope\" value=\"\{challenge.scope}\"><input type=\"hidden\" name=\"state\" value=\"\{challenge.state}\"><input type=\"hidden\" name=\"code_challenge\" value=\"\{challenge.code_challenge}\"><input type=\"hidden\" name=\"code_challenge_method\" value=\"S256\">"
      if challenge.nonce is Some(nonce) {
        b <+ "<input type=\"hidden\" name=\"nonce\" value=\"\{nonce}\">"
      }
      b <+
        "<div class=\"button-row\"><button type=\"submit\" name=\"decision\" value=\"approve\">Approve</button><button type=\"submit\" name=\"decision\" value=\"deny\" class=\"secondary-button\">Deny</button></div></form></section>"
    }),
  )
}

///|
async fn handle_authorization_code_token(
  pool : @database.Database,
  oidc_holder : HumanOidcHolder,
  req : @moonback.Request,
  res : @moonback.Responder,
  configured_origin : String?,
  params : Map[String, String],
) -> Unit {
  let basic = extract_basic_client_auth(req)
  let body_client_id = params.get("client_id").unwrap_or("").trim().to_owned()
  let body_secret = params.get("client_secret").map(s => s.trim().to_owned())
  let (client_id, client_secret) = match basic {
    Some((cid, sec)) => {
      if !body_client_id.is_empty() && body_client_id != cid {
        return send_oauth_error(
          res,
          "invalid_client",
          "Basic auth client_id does not match form client_id",
          status=401,
        )
      }
      (cid, Some(sec))
    }
    None => (body_client_id, body_secret)
  }
  let code = params.get("code").unwrap_or("").trim().to_owned()
  let redirect_uri = params.get("redirect_uri").unwrap_or("").trim().to_owned()
  let code_verifier = params
    .get("code_verifier")
    .unwrap_or("")
    .trim()
    .to_owned()
  let signer = oidc_holder.get()
  let origin = device_verification_origin(req, configured_origin)
  match
    @identity.exchange_oauth_authorization_code(
      pool, signer, origin, client_id, client_secret, code, redirect_uri, code_verifier,
    ) {
    Ok(issued) => {
      let fields : Map[String, Json] = {
        "access_token": Json::string(issued.access_token),
        "token_type": Json::string("Bearer"),
        "expires_in": Json::number(issued.expires_in.to_double()),
        "scope": Json::string(issued.scope),
      }
      if issued.id_token is Some(id_tok) {
        fields["id_token"] = Json::string(id_tok)
      }
      send_oauth_json(res, Json::object(fields))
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
}

///|
fn register_oauth_sso_routes(
  ctx : @moonback.ModuleContext,
  assets : Map[String, String],
  pool : @database.Database,
  configured_origin : String?,
  oidc_holder : HumanOidcHolder,
) -> Unit raise {
  ctx.get("/-/oauth/jwks", async fn(_, res) {
    let signer = oidc_holder.get()
    res.send_json(signer.jwks_json(), headers={
      "cache-control": "public, max-age=300",
    })
  })

  ctx.get("/-/oauth/.well-known/openid-configuration", async fn(req, res) {
    let origin = device_verification_origin(req, configured_origin)
    res.send_json(@identity.HumanOidcSigner::discovery_json(origin), headers={
      "cache-control": "public, max-age=300",
    })
  })

  ctx.get("/-/oauth/authorize", async fn(req, res) {
    let q = req.query()
    let response_type = q.get("response_type").unwrap_or("").trim().to_owned()
    let client_id = q.get("client_id").unwrap_or("").trim().to_owned()
    let redirect_uri = q.get("redirect_uri").unwrap_or("").trim().to_owned()
    let scope = q.get("scope").unwrap_or("").trim().to_owned()
    let state = q.get("state").unwrap_or("").trim().to_owned()
    let code_challenge = q.get("code_challenge").unwrap_or("").trim().to_owned()
    let code_challenge_method = q
      .get("code_challenge_method")
      .unwrap_or("")
      .trim()
      .to_owned()
    let nonce = q.get("nonce").map(s => s.trim().to_owned())
    let actor = @web_context.current_user_from_request(req)
    let challenge = match
      @identity.validate_oauth_authorize(
        pool,
        response_type,
        client_id,
        redirect_uri,
        scope,
        state,
        code_challenge,
        code_challenge_method,
        nonce?,
      ) {
      Ok(c) => c
      Err(err) => {
        res.send_html(
          render_oauth_authorize_error(assets, actor, err.description),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
    }
    guard actor is Some(user) else {
      let query_pairs = [
        ("response_type", "code"),
        ("client_id", challenge.client_id),
        ("redirect_uri", challenge.redirect_uri),
        ("scope", challenge.scope),
        ("state", challenge.state),
        ("code_challenge", challenge.code_challenge),
        ("code_challenge_method", "S256"),
      ]
      if challenge.nonce is Some(n) {
        query_pairs.push(("nonce", n))
      }
      let next_path = oauth_redirect_with_params(
        "/-/oauth/authorize", query_pairs,
      )
      res.send_void(
        status=303,
        headers=@web_context.redirect_headers(
          "/-/login?next=" + @web_context.url_escape_path(next_path),
        ),
      )
      return
    }
    let csrf = @web_context.request_form_token(req, OAUTH_AUTHORIZE_CSRF_SCOPE)
    res.send_html(
      render_oauth_authorize_consent(assets, user, csrf, challenge),
      headers=@web_context.private_page_headers(
        form_action?=oauth_redirect_csp_origin(challenge.redirect_uri),
        document_reload=true,
      ),
    )
  })

  ctx.post("/-/oauth/authorize", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let form = @web_context.protected_form(req, OAUTH_AUTHORIZE_CSRF_SCOPE)
    let response_type = form
      .get("response_type")
      .unwrap_or("")
      .trim()
      .to_owned()
    let client_id = form.get("client_id").unwrap_or("").trim().to_owned()
    let redirect_uri = form.get("redirect_uri").unwrap_or("").trim().to_owned()
    let scope = form.get("scope").unwrap_or("").trim().to_owned()
    let state = form.get("state").unwrap_or("").trim().to_owned()
    let code_challenge = form
      .get("code_challenge")
      .unwrap_or("")
      .trim()
      .to_owned()
    let code_challenge_method = form
      .get("code_challenge_method")
      .unwrap_or("")
      .trim()
      .to_owned()
    let nonce = form.get("nonce").map(s => s.trim().to_owned())
    let decision = form.get("decision").unwrap_or("deny").trim().to_owned()
    let challenge = match
      @identity.validate_oauth_authorize(
        pool,
        response_type,
        client_id,
        redirect_uri,
        scope,
        state,
        code_challenge,
        code_challenge_method,
        nonce?,
      ) {
      Ok(c) => c
      Err(err) => {
        res.send_html(
          render_oauth_authorize_error(assets, Some(actor), err.description),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
    }
    if decision != "approve" {
      let dest = oauth_redirect_with_params(challenge.redirect_uri, [
        ("error", "access_denied"),
        ("state", challenge.state),
      ])
      res.send_void(status=302, headers=@web_context.redirect_headers(dest))
      return
    }
    match @identity.issue_oauth_authorization_code(pool, actor, challenge) {
      Ok(code) => {
        let dest = oauth_redirect_with_params(challenge.redirect_uri, [
          ("code", code),
          ("state", challenge.state),
        ])
        res.send_void(status=302, headers=@web_context.redirect_headers(dest))
      }
      Err(err) => {
        let dest = oauth_redirect_with_params(challenge.redirect_uri, [
          ("error", err.code),
          ("state", challenge.state),
        ])
        res.send_void(status=302, headers=@web_context.redirect_headers(dest))
      }
    }
  })

  ctx.get("/-/oauth/userinfo", async fn(req, res) {
    guard extract_oauth_bearer(req) is Some(token) else {
      return send_oauth_error(
        res,
        "invalid_token",
        "Bearer access token required",
        status=401,
      )
    }
    let info = @identity.load_oauth_userinfo(pool, token) catch {
      @domain.Unauthorized(message~) =>
        return send_oauth_error(res, "invalid_token", message, status=401)
      @domain.Forbidden(message~) =>
        return send_oauth_error(res, "insufficient_scope", message, status=403)
      err => raise err
    }
    let payload : Map[String, Json] = { "sub": Json::string(info.sub) }
    if info.preferred_username is Some(u) {
      payload["preferred_username"] = Json::string(u)
    }
    if info.name is Some(n) {
      payload["name"] = Json::string(n)
    }
    if info.teams is Some(teams) {
      payload["teams"] = Json::array(
        teams.map(t => {
          Json::object({
            "id": Json::string(t.id.to_string()),
            "name_key": Json::string(t.name_key),
            "role": Json::string(t.role),
          })
        }),
      )
      payload["organizations"] = Json::array(
        teams.map(t => {
          Json::object({
            "id": Json::string(t.id.to_string()),
            "slug": Json::string(t.name_key),
            "role": Json::string(t.role),
          })
        }),
      )
    }
    if info.org_teams is Some(org_teams) {
      payload["org_teams"] = Json::array(
        org_teams.map(t => {
          Json::object({
            "org": Json::string(t.org),
            "slug": Json::string(t.slug),
            "role": Json::string(t.role),
          })
        }),
      )
    }
    send_oauth_json(res, Json::object(payload))
  })
}
