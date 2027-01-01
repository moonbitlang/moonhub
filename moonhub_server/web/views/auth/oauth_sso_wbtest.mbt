///|
async fn get_json_with_bearer(
  port : Int32,
  path : String,
  token? : String,
) -> (@http.Response, Json) {
  let client = @http.Client("http://127.0.0.1:\{port}")
  defer client.close()
  let response = match token {
    Some(t) =>
      client.get(path, extra_headers={ "Authorization": "Bearer " + t })
    None => client.get(path)
  }
  let text = client.read_all().text()
  let json = @json.parse(text) catch {
    _ =>
      fail(
        "non-JSON response for \{path}: status=\{response.code} body=\{text}",
      )
  }
  (response, json)
}

///|
fn extract_query_param(location : String, key : String) -> String? {
  guard location.split_once("?") is Some((_, query)) else { return None }
  for pair in query.split("&") {
    if pair.split_once("=") is Some((k, v)) && k == key {
      return Some(v.to_owned())
    }
  }
  None
}

///|
async test "RFC 0007 P1 OAuth2 Authorization Code + PKCE S256 + userinfo + separate human JWKS trust isolation" {
  @page_test.with_test_app(auth_module, (port, pool, sessions) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let alice = @identity.active_user_by_name(pool, "alice")
    let redirect_uri = "http://127.0.0.1:4100/callback"

    // 1. Register an allowlisted confidential client (like moonchat) as site admin.
    let reg = @identity.register_oauth_client(
      pool,
      admin,
      "moonchat-web",
      "MoonChat",
      client_type="confidential",
      allowed_grants=["authorization_code"],
      max_scopes=["openid", "profile", "teams:read"],
      redirect_uris=[redirect_uri],
    )
    let client_secret = reg.client_secret.unwrap()
    assert_true(client_secret.has_prefix("mhs_"))

    // Non-admin cannot register OAuth clients; wildcard/http-non-loopback redirects rejected.
    try
      ignore(
        @identity.register_oauth_client(pool, alice, "evil", "Evil", redirect_uris=[
          "https://evil.example/cb",
        ]),
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non-admin must not register OAuth client")
    }
    assert_false(@identity.valid_oauth_redirect_uri("https://app.example/*"))
    assert_false(@identity.valid_oauth_redirect_uri("http://app.example/cb"))
    assert_true(@identity.valid_oauth_redirect_uri("https://chat.example/cb"))
    assert_true(@identity.valid_oauth_redirect_uri(redirect_uri))

    // 2. Discovery & JWKS publish dedicated human OIDC issuer (<origin>/-/oauth) and EdDSA JWK.
    let (disc_res, disc_json) = get_json_with_bearer(
      port, "/-/oauth/.well-known/openid-configuration",
    )
    assert_eq(disc_res.code, 200)
    assert_eq(json_str(disc_json, "issuer"), "http://127.0.0.1:\{port}/-/oauth")
    assert_eq(
      json_str(disc_json, "jwks_uri"),
      "http://127.0.0.1:\{port}/-/oauth/jwks",
    )
    let (jwks_res, human_jwks) = get_json_with_bearer(port, "/-/oauth/jwks")
    assert_eq(jwks_res.code, 200)
    assert_true(
      human_jwks
      is {
        "keys": [
          { "kty": "OKP", "crv": "Ed25519", "alg": "EdDSA", "use": "sig", .. },
        ],
        ..
      },
    )

    // 3. Invalid redirect_uri or scope escalation is rejected with 400 directly (NO open redirect).
    let verifier = "v".repeat(48)
    let challenge = @identity.pkce_s256_challenge(verifier)
    let state = "state-xyz-123"
    let nonce = "nonce-abc-789"
    let bad_redir_url = "/-/oauth/authorize?response_type=code&client_id=moonchat-web&redirect_uri=" +
      @web_context.url_escape_path("https://evil.example/steal") +
      "&scope=openid&state=\{state}&code_challenge=\{challenge}&code_challenge_method=S256"
    let (bad_redir_res, _) = @http_test.http_get_path_with_cookie(
      port,
      bad_redir_url,
      sessions.alice,
    )
    assert_eq(bad_redir_res.code, 400)

    let over_scope_url = "/-/oauth/authorize?response_type=code&client_id=moonchat-web&redirect_uri=" +
      @web_context.url_escape_path(redirect_uri) +
      "&scope=" +
      @web_context.url_escape_path("openid write") +
      "&state=\{state}&code_challenge=\{challenge}&code_challenge_method=S256"
    let (over_scope_res, _) = @http_test.http_get_path_with_cookie(
      port,
      over_scope_url,
      sessions.alice,
    )
    assert_eq(over_scope_res.code, 400)

    // 4. Valid GET /-/oauth/authorize shows CSRF consent form (never issues code on GET).
    let auth_url = "/-/oauth/authorize?response_type=code&client_id=moonchat-web&redirect_uri=" +
      @web_context.url_escape_path(redirect_uri) +
      "&scope=" +
      @web_context.url_escape_path("openid profile teams:read") +
      "&state=\{state}&code_challenge=\{challenge}&code_challenge_method=S256&nonce=\{nonce}"
    let (anon_res, _) = @http_test.http_get_path(port, auth_url)
    assert_eq(anon_res.code, 303)
    assert_true(
      anon_res.headers
      .get("location")
      .unwrap_or("")
      .has_prefix("/-/login?next="),
    )
    let (consent_res, consent_html) = @http_test.http_get_path_with_cookie(
      port,
      auth_url,
      sessions.alice,
    )
    assert_eq(consent_res.code, 200)
    assert_true(consent_html.contains("MoonChat"))
    assert_true(consent_html.contains("teams:read"))
    assert_true(
      consent_html.contains(
        "action=\"/-/oauth/authorize\" data-native-navigation",
      ),
    )
    assert_eq(consent_res.headers.get("x-moonhub-document-reload"), Some("1"))
    assert_eq(
      consent_res.headers.get("content-security-policy"),
      Some(
        "frame-ancestors 'none'; form-action 'self' http://127.0.0.1:4100; base-uri 'none'",
      ),
    )
    assert_eq(
      oauth_redirect_csp_origin("https://app.example.com:8443/cb?x=1"),
      Some("https://app.example.com:8443"),
    )
    assert_eq(oauth_redirect_csp_origin("https://app.example/*"), None)
    assert_eq(oauth_redirect_csp_origin("https://app.example;evil/cb"), None)
    let csrf = @http_test.extract_attr(
      consent_html, "name=\"csrf_token\"", "value=\"",
    )

    // 5. POST /-/oauth/authorize approves and redirects 302 with single-use code + state.
    let approve_body = "csrf_token=\{@web_context.url_escape_path(csrf)}&response_type=code&client_id=moonchat-web&redirect_uri=\{@web_context.url_escape_path(redirect_uri)}&scope=\{@web_context.url_escape_path("openid profile teams:read")}&state=\{state}&code_challenge=\{challenge}&code_challenge_method=S256&nonce=\{nonce}&decision=approve"
    let (post_res, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/oauth/authorize",
      approve_body,
      sessions.alice,
    )
    assert_eq(post_res.code, 302)
    let location = post_res.headers.get("location").unwrap()
    assert_true(location.has_prefix(redirect_uri + "?"))
    assert_eq(extract_query_param(location, "state"), Some(state))
    let code = extract_query_param(location, "code").unwrap()

    // 6. Wrong PKCE code_verifier -> 400 invalid_grant (does not consume code).
    let (bad_pkce_res, bad_pkce_json) = post_oauth(
      port,
      "/-/oauth/token",
      Json::object({
        "grant_type": Json::string("authorization_code"),
        "client_id": Json::string("moonchat-web"),
        "client_secret": Json::string(client_secret),
        "code": Json::string(code),
        "redirect_uri": Json::string(redirect_uri),
        "code_verifier": Json::string("w".repeat(48)),
      }).stringify(),
      content_type="application/json",
    )
    assert_eq(bad_pkce_res.code, 400)
    assert_eq(json_str(bad_pkce_json, "error"), "invalid_grant")

    // Wrong client_secret -> 401 invalid_client.
    let (bad_sec_res, bad_sec_json) = post_oauth(
      port,
      "/-/oauth/token",
      Json::object({
        "grant_type": Json::string("authorization_code"),
        "client_id": Json::string("moonchat-web"),
        "client_secret": Json::string("mhs_wrong"),
        "code": Json::string(code),
        "redirect_uri": Json::string(redirect_uri),
        "code_verifier": Json::string(verifier),
      }).stringify(),
      content_type="application/json",
    )
    assert_eq(bad_sec_res.code, 401)
    assert_eq(json_str(bad_sec_json, "error"), "invalid_client")

    // 7. Valid exchange -> returns short-lived mh_... access_token + EdDSA id_token!
    let (tok_res, tok_json) = post_oauth(
      port,
      "/-/oauth/token",
      Json::object({
        "grant_type": Json::string("authorization_code"),
        "client_id": Json::string("moonchat-web"),
        "client_secret": Json::string(client_secret),
        "code": Json::string(code),
        "redirect_uri": Json::string(redirect_uri),
        "code_verifier": Json::string(verifier),
      }).stringify(),
      content_type="application/json",
    )
    assert_eq(tok_res.code, 200)
    assert_true(
      tok_res.headers.get("cache-control").unwrap_or("").contains("no-store"),
    )
    let access_token = json_str(tok_json, "access_token")
    let id_token = json_str(tok_json, "id_token")
    assert_true(access_token.has_prefix("mh_"))

    // 8. Replay of already-consumed authorization code is rejected immediately!
    let (replay_res, replay_json) = post_oauth(
      port,
      "/-/oauth/token",
      Json::object({
        "grant_type": Json::string("authorization_code"),
        "client_id": Json::string("moonchat-web"),
        "client_secret": Json::string(client_secret),
        "code": Json::string(code),
        "redirect_uri": Json::string(redirect_uri),
        "code_verifier": Json::string(verifier),
      }).stringify(),
      content_type="application/json",
    )
    assert_eq(replay_res.code, 400)
    assert_eq(json_str(replay_json, "error"), "invalid_grant")

    // 9. GET /-/oauth/userinfo returns sub, preferred_username, name, legacy teams,
    //    structured organizations, and flat org_teams (excluding personal namespace)!
    assert_true(@identity.create_team(pool, alice, "acme-sso", "Acme SSO"))
    let acme_org = @identity.get_team_by_name_key(pool, "acme-sso").unwrap()
    ignore(
      @identity.create_org_team(pool, alice, acme_org, "backend", "Backend"),
    )
    ignore(
      @identity.set_org_team_member(
        pool, alice, acme_org, "backend", "alice", "maintainer",
      ),
    )
    let (ui_res, ui_json) = get_json_with_bearer(
      port,
      "/-/oauth/userinfo",
      token=access_token,
    )
    assert_eq(ui_res.code, 200)
    assert_eq(json_str(ui_json, "sub"), "user:\{alice.id.0}")
    assert_eq(json_str(ui_json, "preferred_username"), "alice")
    guard ui_json is { "teams": Array(teams), .. } else {
      fail("expected teams array in userinfo: " + ui_json.stringify())
    }
    let team_keys = teams.map(item => json_str(item, "name_key"))
    assert_true(team_keys.contains("acme-sso"), msg=ui_json.stringify())
    assert_false(team_keys.contains("alice"), msg=ui_json.stringify())
    guard ui_json is { "organizations": Array(orgs), .. } else {
      fail("expected organizations array in userinfo: " + ui_json.stringify())
    }
    assert_true(
      orgs.any(o => {
        json_str(o, "slug") == "acme-sso" && json_str(o, "role") == "owner"
      }),
      msg=ui_json.stringify(),
    )
    assert_false(
      orgs.any(o => json_str(o, "slug") == "alice"),
      msg=ui_json.stringify(),
    )
    guard ui_json is { "org_teams": Array(org_teams), .. } else {
      fail("expected org_teams array in userinfo: " + ui_json.stringify())
    }
    assert_true(
      org_teams.any(t => {
        json_str(t, "org") == "acme-sso" &&
        json_str(t, "slug") == "backend" &&
        json_str(t, "role") == "maintainer"
      }),
      msg=ui_json.stringify(),
    )
    // Removing from org team updates org_teams live while preserving organizations
    @identity.remove_org_team_member(pool, alice, acme_org, "backend", "alice")
    let (ui_res2, ui_json2) = get_json_with_bearer(
      port,
      "/-/oauth/userinfo",
      token=access_token,
    )
    assert_eq(ui_res2.code, 200)
    guard ui_json2 is { "org_teams": Array(org_teams2), .. } else {
      fail("expected org_teams array after removal: " + ui_json2.stringify())
    }
    assert_false(
      org_teams2.any(t => json_str(t, "slug") == "backend"),
      msg=ui_json2.stringify(),
    )

    // 10. Trust-domain & scope isolation:
    // (a) Identity-only token (openid profile teams:read) CANNOT call /-/api/v1 (read)!
    try
      ignore(@identity.authenticate_access_token(pool, access_token, "read"))
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("identity-only OAuth token must not authenticate repo API")
    }
    // (b) Human id_token verifies against Human JWKS (/-/oauth/jwks)...
    assert_true(@identity.verify_jwt_with_jwks(id_token, human_jwks))
    // ...and FAILS verification against a separate OIDC JWKS (trust-domain isolation)!
    let other_signer = @identity.HumanOidcSigner::ephemeral()
    assert_false(
      @identity.verify_jwt_with_jwks(id_token, other_signer.jwks_json()),
    )
    // (c) A Workflow OIDC JWT (or arbitrary JWT) is REJECTED by /-/oauth/userinfo AND /-/api/v1!
    let (jwt_ui_res, _) = get_json_with_bearer(
      port,
      "/-/oauth/userinfo",
      token=id_token,
    )
    assert_eq(jwt_ui_res.code, 401)
    try
      ignore(@identity.authenticate_access_token(pool, id_token, "read"))
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("JWT must not authenticate access_token API")
    }
  })
}
