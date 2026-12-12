///|
async test "a site registration code is required and is redeemed only after email verification" {
  @web_testkit.with_ssh_settings_app((port, pool, _, _, _) => {
    let code = @test_support.seed_registration_code(pool)
    let (login, page) = @web_testkit.http_get_path(port, "/-/login")
    assert_eq(login.code, 200)
    assert_true(page.contains("href=\"/-/register\">Create an account</a>"))
    let (start, page) = @web_testkit.http_get_path(port, "/-/register")
    assert_eq(start.code, 200)
    assert_eq(start.headers.get("cache-control"), Some("no-store"))
    let browser = start.cookies[0]
    let csrf = @web_testkit.extract_attr(
      page, "name=\"csrf_token\"", "value=\"",
    )
    for
      (form, status) in [
        ("code=\{code}&email=guest@example.com", 403),
        ("csrf_token=\{csrf}&code=invalid&email=guest@example.com", 400),
      ] {
      let (response, _) = @web_testkit.http_post_path_with_cookie(
        port, "/-/register", form, browser,
      )
      assert_eq(response.code, status)
    }
    let request = "csrf_token=\{csrf}&code=\{code}&email=GUEST%40EXAMPLE.COM"
    let (sent, _) = @web_testkit.http_post_path_with_cookie(
      port, "/-/register", request, browser,
    )
    assert_eq(sent.code, 303)
    assert_eq(sent.headers.get("location"), Some("/-/register/verify"))
    let (limited, _) = @web_testkit.http_post_path_with_cookie(
      port, "/-/register", request, browser,
    )
    assert_eq(limited.code, 400)
    let verification_code = pool.with_client(client => {
      assert_eq(client.query_all("SELECT id FROM email_outbox").length(), 1)
      assert_true(
        client.query_opt(
          "SELECT id FROM \"user\" WHERE email = 'guest@example.com'",
        )
        is None,
      )
      let body : String = client
        .query_one(
          "SELECT body FROM email_outbox WHERE template = 'registration_verification'",
        )
        .get_name("body")
      let start = body.find("code is ").unwrap() + "code is ".length()
      body[start:start + 32].to_owned()
    })
    let (verify, html) = @web_testkit.http_get_path_with_cookie(
      port, "/-/register/verify", browser,
    )
    assert_eq(verify.code, 200)
    assert_true(html.contains("guest@example.com"))
    assert_true(!html.contains(code))
    assert_true(!html.contains(verification_code))
    let form = "csrf_token=\{csrf}&password=PermanentPassword123&display_name=Guest"
    let (wrong_code, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/register/verify",
      form + "&username=guest&verification_code=wrong",
      browser,
    )
    assert_eq(wrong_code.code, 400)
    let (collision, _) = @web_testkit.http_post_path_with_cookie(
      port,
      "/-/register/verify",
      form + "&username=workshop&verification_code=\{verification_code}",
      browser,
    )
    assert_eq(collision.code, 400)
    let (registered, _) = @web_testkit.http_post_path_with_cookie(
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
    let (used, _) = @web_testkit.http_post_path_with_cookie(
      port, "/-/register", request, browser,
    )
    assert_eq(used.code, 400)
  })
}
