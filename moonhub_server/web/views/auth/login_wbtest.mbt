///|
async test "HTTP login accepts usernames and emails and preserves only the identifier on failure" {
  @page_test.with_test_app(auth_module, (port, pool, _) => {
    let password = "LoginPassword123"
    {
      let _ = @db_test.set_alice_work_credentials(
        pool,
        @identity.hash_password(password),
      )
    }
    let (response, body) = @http_test.http_get_path(port, "/-/login")
    assert_eq(response.code, 200)
    assert_true(body.contains("Username or email"))
    assert_true(body.contains("autocomplete=\"username\""))
    for identifier in ["alice", "%20ALICE%2BWORK%40EXAMPLE.COM%20"] {
      let cookie = @http_test.login_test_user(port, identifier, password)
      assert_eq(
        @identity.lookup_session_user(pool, cookie.value).unwrap().name_key,
        "alice",
      )
    }
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client
      ..request(Post, "/-/login", extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(
        @utf8.encode("name_key=alice%2Bwork%40example.com&password=wrong"),
      )
      .end_request()
    let body = client.text.read_all()
    assert_eq(response.code, 401)
    assert_true(body.contains("Invalid username, email, or password."))
    assert_true(body.contains("role=\"alert\""))
    assert_true(body.contains("value=\"alice+work@example.com\""))
    assert_true(!body.contains("wrong"))
    assert_true(response.cookies.is_empty())
    let response = client
      ..request(Post, "/-/login", extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(@utf8.encode("name_key=%22%3E%3Cscript%3E&password=wrong"))
      .end_request()
    let body = client.text.read_all()
    assert_eq(response.code, 401)
    assert_true(!body.contains("value=\"\"><script>"))
    @db_test.set_user_status(pool, @db_test.alice_id, "disabled")
    let response = client
      ..request(Post, "/-/login", extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(
        @utf8.encode("name_key=alice%2Bwork%40example.com&password=\{password}"),
      )
      .end_request()
    let body = client.text.read_all()
    assert_eq(response.code, 401)
    assert_true(body.contains("Invalid username, email, or password."))
    assert_true(!body.contains("disabled"))
  })
}

///|
async test "HTTP email login for invitations still requires activation" {
  @page_test.with_test_app(auth_module, (port, pool, _) => {
    let password = "InvitationPassword123"
    {
      let _ = @db_test.seed_login_invitation(
        pool,
        @identity.hash_password(password),
      )
    }
    let cookie = @http_test.login_test_user(
      port, "GUEST%40EXAMPLE.COM", password,
    )
    assert_eq(
      @identity.lookup_invitation_session(pool, cookie.value).unwrap().id,
      41L,
    )
    assert_true(@identity.lookup_session_user(pool, cookie.value) is None)
    let (response, _) = @http_test.http_get_path_with_cookie(port, "/", cookie)
    assert_eq(response.code, 303)
    assert_true(response.headers.get("location") is Some("/-/change-password"))
    let code = @db_test.seed_registration_code(pool)
    let (response, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/change-password",
      "new_password=PermanentPassword123&confirm_password=PermanentPassword123&registration_code=\{code}",
      cookie,
    )
    assert_eq(response.code, 303)
    let permanent = @http_test.login_test_user(
      port, "guest%40example.com", "PermanentPassword123",
    )
    assert_eq(
      @identity.lookup_session_user(pool, permanent.value).unwrap().name_key,
      "guest",
    )
    assert_true(@identity.lookup_invitation_session(pool, cookie.value) is None)
  })
}

///|
test "login rate limiter throttles per account and per IP with bounded buckets" {
  let limiter = LoginRateLimiter::new(
    window_ms=60000L,
    account_limit=5,
    ip_limit=8,
    max_buckets=4,
  )
  for i in 0..<5 {
    let now = 1000L + i.to_int64() * 100L
    assert_eq(limiter.retry_after_seconds("198.51.100.1", "alice", now), None)
    limiter.record_failure("198.51.100.1", "alice", now)
  }
  // Case-insensitive and whitespace-trimmed account key hits lockout.
  assert_eq(
    limiter.retry_after_seconds("198.51.100.1", "  ALICE  ", 2500L),
    Some(59),
  )
  // Another account on the same IP or the same account on another IP stays allowed.
  assert_eq(limiter.retry_after_seconds("198.51.100.1", "bob", 2500L), None)
  assert_eq(limiter.retry_after_seconds("198.51.100.2", "alice", 2500L), None)
  // Window expiry clears the lockout.
  assert_eq(limiter.retry_after_seconds("198.51.100.1", "alice", 61000L), None)
  // A valid sign-in resets prior typos for that (ip, account) pair only.
  for i in 0..<4 {
    limiter.record_failure("198.51.100.3", "carol", 2000L + i.to_int64())
  }
  limiter.record_success("198.51.100.3", "CAROL")
  assert_eq(limiter.retry_after_seconds("198.51.100.3", "carol", 2500L), None)
  // IP-level aggregate counter was NOT cleared by record_success, so 4 more
  // failures across distinct identifiers hit the IP limit (4 + 4 = 8).
  for i in 0..<4 {
    limiter.record_failure("198.51.100.3", "other-\{i}", 2600L + i.to_int64())
  }
  assert_true(
    limiter.retry_after_seconds("198.51.100.3", "brand-new-user", 3000L)
    is Some(_),
  )
  // Bounded bucket map never exceeds max_buckets and prefers preserving locked buckets.
  let bounded = LoginRateLimiter::new(
    window_ms=60000L,
    account_limit=2,
    ip_limit=100,
    max_buckets=3,
  )
  bounded.record_failure("198.51.100.10", "locked", 1000L)
  bounded.record_failure("198.51.100.10", "locked", 1001L)
  bounded.record_failure("198.51.100.10", "noise-1", 1002L)
  bounded.record_failure("198.51.100.10", "noise-2", 1003L)
  bounded.record_failure("198.51.100.10", "noise-3", 1004L)
  assert_true(bounded.account_buckets.length() <= 3)
  assert_true(
    bounded.retry_after_seconds("198.51.100.10", "locked", 1005L) is Some(_),
  )
  // Oversized identifiers collapse cleanly to a bounded sentinel key.
  let huge = String::make(300, 'a')
  assert_eq(normalize_login_key(huge), "__oversized__")
}

///|
async test "HTTP login rate limits repeated failures and isolates other accounts" {
  @page_test.with_test_app(auth_module, (port, pool, _) => {
    let password = "RateLimitPassword123"
    {
      let _ = @db_test.set_fixture_password(
        pool,
        @identity.hash_password(password),
      )
    }
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    // Prior typos below the threshold reset once the user signs in cleanly.
    for i in 1..<=3 {
      let response = client
        ..request(Post, "/-/login", extra_headers={
          "Content-Type": "application/x-www-form-urlencoded",
        })
        ..write(@utf8.encode("name_key=alice&password=typo-\{i}"))
        .end_request()
      let _ = client.read_all()
      assert_eq(response.code, 401)
    }
    let ok_cookie = @http_test.login_test_user(port, "alice", password)
    assert_eq(
      @identity.lookup_session_user(pool, ok_cookie.value).unwrap().name_key,
      "alice",
    )
    // Five consecutive failed attempts return 401; the sixth is rejected with 429.
    for i in 1..<=5 {
      let response = client
        ..request(Post, "/-/login", extra_headers={
          "Content-Type": "application/x-www-form-urlencoded",
        })
        ..write(@utf8.encode("name_key=alice&password=wrong-\{i}"))
        .end_request()
      let _ = client.read_all()
      assert_eq(response.code, 401)
    }
    let throttled = client
      ..request(Post, "/-/login", extra_headers={
        "Content-Type": "application/x-www-form-urlencoded",
        "X-Forwarded-For": "203.0.113.9",
      })
      ..write(@utf8.encode("name_key=ALICE&password=\{password}"))
      .end_request()
    let throttled_body = client.text.read_all()
    assert_eq(throttled.code, 429)
    assert_true(throttled.headers.get("retry-after") is Some(_))
    assert_true(
      throttled.headers.get("cache-control").unwrap_or("").contains("no-store"),
    )
    assert_true(throttled.cookies.is_empty())
    assert_true(throttled_body.contains("Too many failed sign-in attempts"))
    assert_true(throttled_body.contains("role=\"alert\""))
    assert_true(throttled_body.contains("value=\"ALICE\""))
    assert_true(!throttled_body.contains(password))
    // Another user behind the same IP can still sign in normally.
    let bob_cookie = @http_test.login_test_user(port, "bob", password)
    assert_eq(
      @identity.lookup_session_user(pool, bob_cookie.value).unwrap().name_key,
      "bob",
    )
  })
}
