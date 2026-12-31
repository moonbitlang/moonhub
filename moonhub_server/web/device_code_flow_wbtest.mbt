///|
async test "device code end-to-end token authenticates API v1 and revokes in Account settings" {
  @web_testkit.with_server(app_module, (port, _, sessions) => {
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let form_hdr : @http.Headers = {
      "Content-Type": "application/x-www-form-urlencoded",
    }
    let start_res = client
      ..request(Post, "/-/oauth/device/code", extra_headers=form_hdr)
      ..write(
        @utf8.encode(
          "client_id=moonhub-cli&scope=read%20write&device_name=e2e-cli&expires_days=7",
        ),
      )
      .end_request()
    assert_eq(start_res.code, 200)
    guard @json.parse(client.text.read_all())
      is {
        "device_code": String(device_code),
        "user_code": String(user_code),
        ..
      } else {
      fail("unexpected device start response")
    }
    let alice = sessions.alice
    let (device_res, device_body) = @http_test.http_get_path_with_cookie(
      port,
      "/-/device?user_code=\{user_code}",
      alice,
    )
    assert_eq(device_res.code, 200)
    let csrf = @http_test.extract_attr(
      device_body, "name=\"csrf_token\"", "value=\"",
    )
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port,
        "/-/device",
        "csrf_token=\{csrf}&action=approve&user_code=\{user_code}",
        alice,
      ).0.code,
      200,
    )
    let token_res = client
      ..request(Post, "/-/oauth/token", extra_headers=form_hdr)
      ..write(
        @utf8.encode(
          "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&client_id=moonhub-cli&device_code=\{device_code}",
        ),
      )
      .end_request()
    assert_eq(token_res.code, 200)
    guard @json.parse(client.text.read_all())
      is { "access_token": String(access_token), .. } else {
      fail("unexpected device token response")
    }
    let (user_status, user_json) = @http_test.api_request(
      port,
      "/user",
      access_token,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(user_status, 200)
    assert_true(user_json is { "username": String("alice"), .. })

    let (tokens_res, tokens_body) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/tokens", alice,
    )
    assert_eq(tokens_res.code, 200)
    let revoke_action = @http_test.extract_attr(
      tokens_body, "<strong>MoonHub CLI (e2e-cli)</strong>", "action=\"",
    )
    assert_true(
      revoke_action.has_prefix("/-/settings/tokens/") &&
      revoke_action.has_suffix("/revoke"),
    )
    let tokens_csrf = @http_test.extract_attr(
      tokens_body, "name=\"csrf_token\"", "value=\"",
    )
    let (revoke_res, _) = @http_test.http_post_path_with_cookie(
      port,
      revoke_action,
      "csrf_token=\{tokens_csrf}",
      alice,
    )
    assert_eq(
      (revoke_res.code, revoke_res.headers.get("location")),
      (303, Some("/-/settings/tokens")),
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/user",
        access_token,
        None,
        prefix="/-/api/v1",
      ).0,
      401,
    )
  })
}
