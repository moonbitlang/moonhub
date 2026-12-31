///|
async test "SSH site settings require admin access and session-bound CSRF" {
  @web_testkit.with_server(app_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let admin = sessions.admin
    let (anonymous, _) = @http_test.http_get_path(port, "/-/admin/settings/ssh")
    assert_eq(anonymous.code, 303)
    let (denied, _) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/settings/ssh", alice,
    )
    assert_eq(denied.code, 403)
    let (page, body) = @http_test.http_get_path_with_cookie(
      port, "/-/admin/settings/ssh", admin,
    )
    assert_eq(page.code, 200)
    assert_true(page.headers.get("cache-control") is Some("no-store"))
    let token = @http_test.extract_attr(body, "name=\"csrf_token\"", "value=\"")
    let wrong_scope = @http_test.settings_form_token(port, admin)
    for csrf in ["", "forged", wrong_scope] {
      let (rejected, _) = @http_test.http_post_path_with_cookie(
        port,
        "/-/admin/settings/ssh",
        "csrf_token=\{csrf}&host=git.example.com&port=12222",
        admin,
      )
      assert_eq(rejected.code, 403)
    }
    let (forbidden, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/admin/settings/ssh",
      "csrf_token=\{token}&host=git.example.com&port=12222",
      alice,
    )
    assert_eq(forbidden.code, 403)
    assert_true(
      @repository.effective_ssh_endpoint(
        pool, @repository.no_ssh_address_config,
      )
      is None,
    )
    let (invalid, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/admin/settings/ssh",
      "csrf_token=\{token}&host=0.0.0.0&port=22",
      admin,
    )
    assert_eq(invalid.code, 400)
    let (saved, _) = @http_test.http_post_path_with_cookie(
      port,
      "/-/admin/settings/ssh",
      "csrf_token=\{token}&host=Git.Example.com&port=12222",
      admin,
    )
    assert_eq(saved.code, 303)
    assert_eq(
      @repository.effective_ssh_endpoint(
        pool, @repository.no_ssh_address_config,
      )
      .unwrap()
      .authority(),
      "git.example.com:12222",
    )
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let cross_site = client
      ..request(Post, "/-/admin/settings/ssh", extra_headers={
        "Cookie": "\{admin.name}=\{admin.value}",
        "Sec-Fetch-Site": "cross-site",
        "Content-Type": "application/x-www-form-urlencoded",
      })
      ..write(@utf8.encode("csrf_token=\{token}&host=other.example&port=22"))
      .end_request()
    client.skip_response_body()
    assert_eq(cross_site.code, 403)
  })
}

///|
async test "deployment SSH endpoint override is visible readonly and authoritative" {
  @web_testkit.with_server(
    app_module,
    (port, pool, sessions) => {
      let alice = sessions.alice
      let admin_cookie = sessions.admin
      let admin = @identity.active_user_by_name(pool, "admin")
      @repository.save_ssh_endpoint(
        pool, admin, @repository.no_ssh_address_config, "saved.example", "22",
      )
      assert_eq(
        @repository.effective_ssh_endpoint(
          pool, @web_testkit.test_ssh_addresses,
        )
        .unwrap()
        .authority(),
        "git.example.com:12222",
      )
      let (_, body) = @http_test.http_get_path_with_cookie(
        port, "/-/admin/settings/ssh", admin_cookie,
      )
      assert_true(body.contains("Managed by deployment configuration"))
      assert_true(body.contains("class=\"ssh-address-fields\" disabled"))
      assert_true(body.contains("ssh://git@ssh:2222"))
      let token = @http_test.extract_attr(
        body, "name=\"csrf_token\"", "value=\"",
      )
      let (locked, _) = @http_test.http_post_path_with_cookie(
        port,
        "/-/admin/settings/ssh",
        "csrf_token=\{token}&host=other.example&port=22",
        admin_cookie,
      )
      assert_eq(locked.code, 403)
      assert_eq(
        @repository.effective_ssh_endpoint(
          pool, @repository.no_ssh_address_config,
        )
        .unwrap()
        .authority(),
        "saved.example:22",
      )
      let (_, repo) = @http_test.http_get_path_with_cookie(
        port, "/alice/demo", alice,
      )
      assert_true(
        repo.contains("ssh://git@git.example.com:12222/alice/demo.git"),
      )
      assert_true(!repo.contains("ssh://git@ssh:2222"))
    },
    addresses=@web_testkit.test_ssh_addresses,
  )
}
