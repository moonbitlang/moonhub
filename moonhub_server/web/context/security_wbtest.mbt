///|
test "forwarded_proto_is_https and cookie_has_secure_attr parse header values accurately" {
  assert_true(
    forwarded_proto_is_https("for=192.0.2.43;proto=https;by=203.0.113.43"),
  )
  assert_true(forwarded_proto_is_https("for=192.0.2.43; Proto=HTTPS"))
  assert_false(forwarded_proto_is_https("for=192.0.2.43;proto=http"))
  assert_false(forwarded_proto_is_https(""))
  assert_true(
    cookie_has_secure_attr(
      "moonhub_session=abc; Path=/; HttpOnly; SameSite=Lax; Secure",
    ),
  )
  assert_false(
    cookie_has_secure_attr(
      "moonhub_session=abc; Path=/; HttpOnly; SameSite=Lax",
    ),
  )
}

///|
async test "http_security_headers_middleware sets defensive defaults, preserves stricter headers, and upgrades cookies over HTTPS" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      Module(ctx => {
        ctx.add_middleware(http_security_headers_middleware())
        ctx.get("/normal", async fn(_, res) { res.send_text("ok") })
        ctx.get("/strict", async fn(_, res) {
          res.send_text("ok", headers={
            "Content-Security-Policy": "default-src 'none'; sandbox",
            "Referrer-Policy": "no-referrer",
          })
        })
        ctx.get("/login", async fn(_, res) {
          res.send_void(status=303, headers=login_headers("tok123", "/"))
        })
      }),
    )
    defer app.close()
    let listener = @moonback.listen(host="127.0.0.1", port=0)
    let port = listener.local_addr().port.to_int()
    group.spawn_bg(no_wait=true, () => app.serve(listener))

    let (normal, _) = @http.get("http://127.0.0.1:\{port}/normal")
    assert_eq(normal.code, 200)
    assert_eq(normal.headers.get("x-content-type-options"), Some("nosniff"))
    assert_eq(normal.headers.get("x-frame-options"), Some("DENY"))
    assert_eq(
      normal.headers.get("referrer-policy"),
      Some("strict-origin-when-cross-origin"),
    )
    assert_eq(
      normal.headers.get("content-security-policy"),
      Some("frame-ancestors 'none'; base-uri 'self'; object-src 'none'"),
    )

    let (strict, _) = @http.get("http://127.0.0.1:\{port}/strict")
    assert_eq(
      strict.headers.get("content-security-policy"),
      Some("default-src 'none'; sandbox"),
    )
    assert_eq(strict.headers.get("referrer-policy"), Some("no-referrer"))

    let (plain_login, _) = @http.get("http://127.0.0.1:\{port}/login")
    assert_eq(plain_login.code, 303)
    let plain_cookie = plain_login.cookies
      .iter()
      .find_first(c => c.name == session_cookie_name)
      .unwrap()
    assert_true(plain_cookie.http_only)
    assert_false(plain_cookie.secure)

    let (https_login, _) = @http.get("http://127.0.0.1:\{port}/login", headers={
      "X-Forwarded-Proto": "https",
    })
    assert_eq(https_login.code, 303)
    let https_cookie = https_login.cookies
      .iter()
      .find_first(c => c.name == session_cookie_name)
      .unwrap()
    assert_true(https_cookie.http_only)
    assert_true(https_cookie.secure)

    let (forwarded_login, _) = @http.get("http://127.0.0.1:\{port}/login", headers={
      "Forwarded": "for=203.0.113.10;proto=https",
    })
    let forwarded_cookie = forwarded_login.cookies
      .iter()
      .find_first(c => c.name == session_cookie_name)
      .unwrap()
    assert_true(forwarded_cookie.secure)
  })
}
