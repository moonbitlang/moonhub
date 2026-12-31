///|
async test "anonymous password recovery works end to end without authenticating the reset session" {
  @page_test.with_test_app(auth_module, (port, pool, sessions) => {
    let alice_cookie = sessions.alice
    let bob_cookie = sessions.bob
    {
      let _ = @db_test.set_alice_email(pool)
    }
    let (_, login_page) = @http_test.http_get_path(port, "/-/login")
    assert_true(login_page.contains("href=\"/-/forgot-password\""))
    let (page, body) = @http_test.http_get_path(port, "/-/forgot-password")
    assert_eq(page.code, 200)
    assert_true(page.headers.get("cache-control") is Some("no-store"))
    assert_true(page.headers.get("referrer-policy") is Some("no-referrer"))
    let cookie = page.cookies[0]
    assert_eq(cookie.name, recovery_cookie_name)
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    assert_true(!body.contains(cookie.value))
    let (requested, body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/forgot-password",
      "email=ALICE%40EXAMPLE.COM&csrf_token=\{csrf}",
      cookie,
    )
    assert_eq(requested.code, 200)
    assert_true(body.contains("If an active account matches that email"))
    assert_true(body.contains("value=\"alice@example.com\""))
    let code = {
      let body : String = @db_test.message_body(pool)
      let start = body.find("Reset code: ").unwrap() + "Reset code: ".length()
      body[start:start + 32].to_owned()
    }
    assert_true(!body.contains(code))
    let (private_page, _) = @http_test.http_get_path_with_cookie(
      port, "/-/settings/profile", cookie,
    )
    assert_eq(private_page.code, 303)
    assert_true(private_page.headers.get("location") is Some("/-/login"))
    let (invalid, body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/reset-password",
      "email=alice%40example.com&code=\{code}&new_password=NewPassword123&confirm_password=DifferentPassword123&csrf_token=\{csrf}",
      cookie,
    )
    assert_eq(invalid.code, 400)
    assert_true(body.contains("New passwords do not match."))
    assert_true(body.contains("value=\"\{code}\""))
    assert_true(!body.contains("NewPassword123"))
    assert_true(
      @identity.lookup_session_user(pool, alice_cookie.value) is Some(_),
    )
    let payload = "email=alice%40example.com&code=\{code}&new_password=NewPassword123&confirm_password=NewPassword123&csrf_token=\{csrf}"
    let (reset, body) = @http_test.http_post_path_with_cookie(
      port, "/-/reset-password", payload, cookie,
    )
    assert_eq(reset.code, 200)
    assert_true(reset.headers.get("cache-control") is Some("no-store"))
    assert_true(body.contains("Your password has been reset."))
    assert_true(!body.contains(code) && !body.contains("NewPassword123"))
    assert_true(reset.cookies.iter().all(cookie => cookie.value.is_empty()))
    assert_true(@identity.lookup_session_user(pool, alice_cookie.value) is None)
    assert_true(
      @identity.lookup_session_user(pool, bob_cookie.value) is Some(_),
    )
    let signed_in = @http_test.login_test_user(port, "alice", "NewPassword123")
    assert_eq(
      @identity.lookup_session_user(pool, signed_in.value).unwrap().name_key,
      "alice",
    )
    let (replayed, body) = @http_test.http_post_path_with_cookie(
      port, "/-/reset-password", payload, cookie,
    )
    assert_eq(replayed.code, 400)
    assert_true(body.contains("Invalid or expired reset code."))
  })
}

///|
async test "recovery pages remain public for invitation sessions and reject unprotected posts" {
  @page_test.with_test_app(auth_module, (port, pool, _) => {
    let invitation_cookie = {
      let _ = @db_test.seed_reset_invitation(pool)
      pool.with_transaction(tx => {
        @web_context.session_cookie(
          @identity.create_invitation_session_token(tx, 44L),
        )
      })
    }
    for path in ["/-/forgot-password", "/-/reset-password"] {
      let (response, _) = @http_test.http_get_path_with_cookie(
        port, path, invitation_cookie,
      )
      assert_eq(response.code, 200)
      let client = @http.ClientConnection("http://127.0.0.1:\{port}")
      defer client.close()
      let response = client
        ..request(Post, path, extra_headers={
          "Content-Type": "application/x-www-form-urlencoded",
        })
        ..write(@utf8.encode("email=alice%40example.com"))
        .end_request()
      client.skip_response_body()
      assert_eq(response.code, 403)
    }
    let (response, body) = @http_test.http_get_path(port, "/-/forgot-password")
    let cookie = response.cookies[0]
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    for path in ["/-/forgot-password", "/-/reset-password"] {
      let (response, _) = @http_test.http_post_path_with_cookie(
        port, path, "email=alice%40example.com&csrf_token=wrong", cookie,
      )
      assert_eq(response.code, 403)
      let client = @http.ClientConnection("http://127.0.0.1:\{port}")
      defer client.close()
      let response = client
        ..request(Post, path, extra_headers={
          "Cookie": "\{cookie.name}=\{cookie.value}",
          "Content-Type": "application/x-www-form-urlencoded",
          "Sec-Fetch-Site": "cross-site",
        })
        ..write(@utf8.encode("email=alice%40example.com&csrf_token=\{csrf}"))
        .end_request()
      client.skip_response_body()
      assert_eq(response.code, 403)
    }
    assert_true(@db_test.reset_count(pool) == 0)
  })
}

///|
async test "recovery responses do not disclose account existence and invalid forms preserve safe input" {
  @page_test.with_test_app(auth_module, (port, pool, _) => {
    {
      let _ = @db_test.set_alice_email(pool)
    }
    let (response, body) = @http_test.http_get_path(port, "/-/forgot-password")
    let cookie = response.cookies[0]
    let csrf = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let (response, unknown) = @http_test.http_post_path_with_cookie(
      port,
      "/-/forgot-password",
      "email=unknown%40example.com&csrf_token=\{csrf}",
      cookie,
    )
    assert_eq(response.code, 200)
    let (response, known) = @http_test.http_post_path_with_cookie(
      port,
      "/-/forgot-password",
      "email=alice%40example.com&csrf_token=\{csrf}",
      cookie,
    )
    assert_eq(response.code, 200)
    assert_eq(
      known.replace_all(old="alice@example.com", new="unknown@example.com"),
      unknown,
    )
    let (response, throttled) = @http_test.http_post_path_with_cookie(
      port,
      "/-/forgot-password",
      "email=alice%40example.com&csrf_token=\{csrf}",
      cookie,
    )
    assert_eq(response.code, 200)
    assert_eq(throttled, known)
    let (response, body) = @http_test.http_post_path_with_cookie(
      port,
      "/-/forgot-password",
      "email=%22%3E%3Cscript%3E&csrf_token=\{csrf}",
      cookie,
    )
    assert_eq(response.code, 400)
    assert_true(body.contains("Enter a valid email address."))
    assert_true(!body.contains("value=\"\"><script>"))
    for password in ["short", "a".repeat(73)] {
      let (response, body) = @http_test.http_post_path_with_cookie(
        port,
        "/-/reset-password",
        "email=alice%40example.com&code=invalid&new_password=\{password}&confirm_password=\{password}&csrf_token=\{csrf}",
        cookie,
      )
      assert_eq(response.code, 400)
      assert_true(body.contains("New password must be"))
    }
    assert_eq(@db_test.reset_count(pool), 1)
    assert_eq(
      (@db_test.alice_password_hash(pool).password_hash : String),
      "test",
    )
  })
}
