///|
async test "a site registration code is required and is redeemed only after email verification" {
  @page_test.with_test_app(auth_module, (port, pool, _) => {
    let code = @db_test.seed_registration_code(pool)
    let (login, page) = @http_test.http_get_path(port, "/-/login")
    assert_eq(login.code, 200)
    assert_true(page.contains("href=\"/-/register\">Create an account</a>"))
    let (start, page) = @http_test.http_get_path(port, "/-/register")
    assert_eq(start.code, 200)
    assert_eq(start.headers.get("cache-control"), Some("no-store"))
    let browser = start.cookies[0]
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")
    for
      (form, status) in [
        ("code=\{code}&email=guest@example.com", 403),
        ("csrf_token=\{csrf}&code=invalid&email=guest@example.com", 400),
      ] {
      let (response, _) = @http_test.http_post_path_with_cookie(
        port, "/-/register", form, browser,
      )
      assert_eq(response.code, status)
    }
    let request = "csrf_token=\{csrf}&code=\{code}&email=GUEST%40EXAMPLE.COM"
    let (sent, _) = @http_test.http_post_path_with_cookie(
      port, "/-/register", request, browser,
    )
    assert_eq(sent.code, 303)
    assert_eq(sent.headers.get("location"), Some("/-/register/verify"))
    let (limited, _) = @http_test.http_post_path_with_cookie(
      port, "/-/register", request, browser,
    )
    assert_eq(limited.code, 400)
    let verification_code = {
      assert_eq(@db_test.outbox_count(pool), 1)
      assert_true(!@db_test.registered_guest_id(pool))
      let body : String = @db_test.verification_message_body(pool)
      let start = body.find("code is ").unwrap() + "code is ".length()
      body[start:start + 32].to_owned()
    }
    let (verify, html) = @http_test.http_get_path_with_cookie(
      port, "/-/register/verify", browser,
    )
    assert_eq(verify.code, 200)
    assert_true(html.contains("guest@example.com"))
    assert_true(!html.contains(code))
    assert_true(!html.contains(verification_code))
    let form = "csrf_token=\{csrf}&password=PermanentPassword123&display_name=Guest"
    let (wrong_code, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/register/verify",
      form + "&username=guest&verification_code=wrong",
      browser,
    )
    assert_eq(wrong_code.code, 400)
    let (collision, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/register/verify",
      form + "&username=workshop&verification_code=\{verification_code}",
      browser,
    )
    assert_eq(collision.code, 400)
    let (registered, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/register/verify",
      form + "&username=guest&verification_code=\{verification_code}",
      browser,
    )
    assert_eq(registered.code, 303)
    assert_eq(registered.headers.get("location"), Some("/-/teams"))
    let session = registered.cookies
      .iter()
      .find_first(cookie => cookie.name == @web_context.session_cookie_name)
      .unwrap()
    let user = @identity.lookup_session_user(pool, session.value).unwrap()
    assert_eq(user.name_key, "guest")
    assert_true(!user.is_site_admin)
    assert_eq(
      @identity.personal_namespace(pool, user).unwrap().name_key,
      "guest",
    )
    assert_true(
      @identity.authenticate_user(
        pool, "guest@example.com", "PermanentPassword123",
      )
      is Some(_),
    )
    let (used, _) = @http_test.http_post_path_with_cookie(
      port, "/-/register", request, browser,
    )
    assert_eq(used.code, 400)
  })
}

///|
async test "registration and email verification endpoints enforce rate limits with 429 and Retry-After" {
  @page_test.with_test_app(auth_module, (port, pool, _) => {
    let code = @db_test.seed_registration_code(pool)
    let (start, page) = @http_test.http_get_path(port, "/-/register")
    assert_eq(start.code, 200)
    let browser = start.cookies[0]
    let csrf = @http_test.extract_attr(page, "name=\"csrf_token\"", "value=\"")

    // Repeated invalid registration attempts for the same email trip 429 after 5 requests.
    let bad_form = "csrf_token=\{csrf}&code=wrong-code&email=spam@example.com"
    for _i = 0; _i < 5; _i = _i + 1 {
      let (resp, _) = @http_test.http_post_path_with_cookie(
        port, "/-/register", bad_form, browser,
      )
      assert_eq(resp.code, 400)
    }
    let (throttled, body) = @http_test.http_post_path_with_cookie(
      port, "/-/register", bad_form, browser,
    )
    assert_eq(throttled.code, 429)
    assert_true(throttled.headers.get("retry-after") is Some(_))
    assert_true(body.contains("Too many"))

    // Another email still proceeds until verification brute-force hits its own limiter.
    let ok_form = "csrf_token=\{csrf}&code=\{code}&email=victim@example.com"
    let (sent, _) = @http_test.http_post_path_with_cookie(
      port, "/-/register", ok_form, browser,
    )
    assert_eq(sent.code, 303)
    let bad_verify = "csrf_token=\{csrf}&username=victim&display_name=Victim&password=PermanentPassword123&verification_code=bad"
    for _i = 0; _i < 5; _i = _i + 1 {
      let (resp, _) = @http_test.http_post_path_with_cookie(
        port, "/-/register/verify", bad_verify, browser,
      )
      assert_eq(resp.code, 400)
    }
    let (verify_throttled, _) = @http_test.http_post_path_with_cookie(
      port, "/-/register/verify", bad_verify, browser,
    )
    assert_eq(verify_throttled.code, 429)
    assert_true(verify_throttled.headers.get("retry-after") is Some(_))
  })
}
