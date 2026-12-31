///|
async fn post_oauth(
  port : Int32,
  path : String,
  body : String,
  content_type~ : String = "application/x-www-form-urlencoded",
) -> (@http.ResponseHeader, Json) {
  let client = @http.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let response = client
    ..request(Post, path, extra_headers={ "Content-Type": content_type })
    ..write(@utf8.encode(body))
    .end_request()
  (response, @json.parse(client.text.read_all()))
}

///|
fn json_str(obj : Json, key : String) -> String {
  guard obj is Object(map) && map.get(key) is Some(String(value)) else {
    abort("missing string field \{key}")
  }
  value
}

///|
test "safe login next only accepts normalized device code paths" {
  assert_eq(safe_login_next(Some("/-/device")), Some("/-/device"))
  assert_eq(
    safe_login_next(Some("/-/device?user_code=abcd-efgh")),
    Some("/-/device?user_code=ABCD-EFGH"),
  )
  for
    bad in [
      None,
      Some(""),
      Some("/"),
      Some("https://evil.example"),
      Some("//evil.example/-/device"),
      Some("/-/device?user_code=ABCD-EFGH&extra=1"),
      Some("/-/device?user_code=INVALID!"),
      Some("/-/settings/tokens"),
    ] {
    assert_eq(safe_login_next(bad), None)
  }
}

///|
async test "HTTP device code flow enforces GET safety, CSRF, login redirect, high-privilege warnings and slow_down" {
  @page_test.with_test_app(auth_module, (port, pool, sessions) => {
    let password = "DeviceLoginPass123"
    ignore(
      @db_test.set_fixture_password(pool, @identity.hash_password(password)),
    )
    let (start_res, start_json) = post_oauth(
      port,
      "/-/oauth/device/code",
      Json::object({
        "client_id": Json::string("moonhub-cli"),
        "scope": Json::string("read write merge"),
        "device_name": Json::string("<script>laptop</script>"),
        "expires_days": Json::number(14.0),
      }).stringify(),
      content_type="application/json",
    )
    assert_eq(start_res.code, 200)
    assert_true(
      start_res.headers.get("cache-control").unwrap_or("").contains("no-store"),
    )
    let device_code = json_str(start_json, "device_code")
    let user_code = json_str(start_json, "user_code")
    assert_eq(
      json_str(start_json, "verification_uri"),
      "http://127.0.0.1:\{port}/-/device",
    )
    assert_eq(
      json_str(start_json, "verification_uri_complete"),
      "http://127.0.0.1:\{port}/-/device?user_code=\{user_code}",
    )

    // Pending -> immediate repeat triggers slow_down.
    let poll_body = "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&client_id=moonhub-cli&device_code=\{device_code}"
    let (p1, p1j) = post_oauth(port, "/-/oauth/token", poll_body)
    assert_eq((p1.code, json_str(p1j, "error")), (400, "authorization_pending"))
    assert_true(
      p1.headers.get("cache-control").unwrap_or("").contains("no-store"),
    )
    let (p2, p2j) = post_oauth(port, "/-/oauth/token", poll_body)
    assert_eq((p2.code, json_str(p2j, "error")), (400, "slow_down"))

    // Anonymous GET redirects to login with ?next= and returns after sign-in.
    let (anon, _) = @http_test.http_get_path(
      port,
      "/-/device?user_code=\{user_code}",
    )
    assert_eq(anon.code, 303)
    assert_eq(
      anon.headers.get("location"),
      Some("/-/login?next=%2F-%2Fdevice%3Fuser_code%3D\{user_code}"),
    )
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let login_res = client
      ..request(Post, "/-/login", extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(
        @utf8.encode(
          "name_key=alice&password=\{password}&next=%2F-%2Fdevice%3Fuser_code%3D\{user_code}",
        ),
      )
      .end_request()
    ignore(client.read_all())
    assert_eq(
      (login_res.code, login_res.headers.get("location")),
      (303, Some("/-/device?user_code=\{user_code}")),
    )

    // Authenticated GET prefills only and never auto-approves; invalid CSRF fails with 403.
    let alice = sessions.alice
    let (get_res, get_body) = @http_test.http_get_path_with_cookie(
      port,
      "/-/device?user_code=\{user_code}",
      alice,
    )
    assert_eq(get_res.code, 200)
    assert_true(
      get_res.headers.get("cache-control").unwrap_or("").contains("no-store"),
    )
    assert_true(get_body.contains("value=\"\{user_code}\""))
    let code_hash = @identity.hash_device_code(device_code)
    assert_eq(@db_test.device_code_row_status(pool, code_hash), Some("pending"))
    let (bad_csrf, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/device",
      "action=approve&user_code=\{user_code}&csrf_token=invalid",
      alice,
    )
    assert_eq(bad_csrf.code, 403)
    assert_eq(@db_test.device_code_row_status(pool, code_hash), Some("pending"))

    // Lookup escapes device_name and warns on high-privilege scopes; Approve redeems once.
    let csrf = @http_test.extract_attr(
      get_body, "name=\"csrf_token\"", "value=\"",
    )
    let (lookup_res, lookup_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/device",
      "csrf_token=\{csrf}&action=lookup&user_code=\{user_code}",
      alice,
    )
    assert_eq(lookup_res.code, 200)
    assert_true(
      lookup_body.contains("MoonHub CLI") &&
      lookup_body.contains("high-privilege permissions"),
    )
    assert_true(
      lookup_body.contains("&lt;script&gt;laptop&lt;/script&gt;") &&
      !lookup_body.contains("<script>laptop</script>"),
    )
    assert_true(
      lookup_body.contains("Merge pull requests") &&
      lookup_body.contains("14 days"),
    )

    let (ok_res, ok_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/device",
      "csrf_token=\{csrf}&action=approve&user_code=\{user_code}",
      alice,
    )
    assert_eq(ok_res.code, 200)
    assert_true(ok_body.contains("Device authorized"))
    let (tok_res, tok_json) = post_oauth(port, "/-/oauth/token", poll_body)
    assert_eq(tok_res.code, 200)
    assert_true(
      @identity.valid_access_token(json_str(tok_json, "access_token")),
    )
    assert_eq(
      (json_str(tok_json, "token_type"), json_str(tok_json, "scope")),
      ("Bearer", "read write merge"),
    )
    let (replay, replay_json) = post_oauth(port, "/-/oauth/token", poll_body)
    assert_eq(
      (replay.code, json_str(replay_json, "error")),
      (400, "expired_token"),
    )
  })
}

///|
async test "HTTP device endpoints enforce verification and creation rate limits and deny flow" {
  @page_test.with_test_app(auth_module, (port, _, sessions) => {
    let (_, page_body) = @http_test.http_get_path_with_cookie(
      port,
      "/-/device",
      sessions.alice,
    )
    let csrf = @http_test.extract_attr(
      page_body, "name=\"csrf_token\"", "value=\"",
    )
    for i in 1..<=5 {
      let (res, _) = @http_test.http_post_path_with_cookie(
        port,
        "/-/device",
        "csrf_token=\{csrf}&action=lookup&user_code=2345-678\{i}",
        sessions.alice,
      )
      assert_eq(res.code, 400)
    }
    let (throttled, body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/device",
      "csrf_token=\{csrf}&action=lookup&user_code=2345-6789",
      sessions.alice,
    )
    assert_eq(throttled.code, 429)
    assert_true(
      throttled.headers.get("retry-after") is Some(_) &&
      body.contains("Too many invalid device code attempts"),
    )

    // Deny flow via Bob + 10-req/min start rate limit.
    let (start_res, start_json) = post_oauth(
      port, "/-/oauth/device/code", "client_id=moonhub-cli&scope=read",
    )
    assert_eq(start_res.code, 200)
    let (_, bob_page) = @http_test.http_get_path_with_cookie(
      port,
      "/-/device",
      sessions.bob,
    )
    let bob_csrf = @http_test.extract_attr(
      bob_page, "name=\"csrf_token\"", "value=\"",
    )
    let (deny_res, deny_body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/device",
      "csrf_token=\{bob_csrf}&action=deny&user_code=\{json_str(start_json, "user_code")}",
      sessions.bob,
    )
    assert_eq(deny_res.code, 200)
    assert_true(deny_body.contains("Authorization denied"))
    let (poll_res, poll_json) = post_oauth(
      port,
      "/-/oauth/token",
      "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&client_id=moonhub-cli&device_code=\{json_str(start_json, "device_code")}",
    )
    assert_eq(
      (poll_res.code, json_str(poll_json, "error")),
      (400, "access_denied"),
    )

    for _ in 1..<=9 {
      assert_eq(
        post_oauth(
          port, "/-/oauth/device/code", "client_id=moonhub-cli&scope=read",
        ).0.code,
        200,
      )
    }
    let (limit_res, limit_json) = post_oauth(
      port, "/-/oauth/device/code", "client_id=moonhub-cli&scope=read",
    )
    assert_eq(
      (limit_res.code, json_str(limit_json, "error")),
      (429, "temporarily_unavailable"),
    )
    assert_true(limit_res.headers.get("retry-after") is Some(_))
  })
}
