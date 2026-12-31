///|
async test "clone URLs use live site configuration and never request host headers" {
  @page_test.with_test_app(browser_pages, (port, pool, sessions) => {
    let alice = sessions.alice
    let (_, initial) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", alice,
    )
    assert_true(initial.contains("SSH clone address is not configured."))
    assert_true(!initial.contains("data-clone-url"))
    let admin = @identity.active_user_by_name(pool, "admin")
    @repository.save_ssh_endpoint(
      pool, admin, @repository.no_ssh_address_config, "git.example.com", "12222",
    )
    let (_, configured) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", alice,
    )
    assert_true(
      configured.contains("ssh://git@git.example.com:12222/alice/demo.git"),
    )
    assert_true(configured.contains("data-clone-copy"))
    assert_true(!configured.contains("aria-label=\"Site settings\""))
    @repository.save_ssh_endpoint(
      pool, admin, @repository.no_ssh_address_config, "new.example.com", "22",
    )
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client
      ..request(Get, "/alice/demo", extra_headers={
        "Cookie": "\{alice.name}=\{alice.value}",
        "Host": "forged.example",
        "X-Forwarded-Host": "forged.example",
      })
      .end_request()
    let body = client.text.read_all()
    assert_eq(response.code, 200)
    assert_true(body.contains("ssh://git@new.example.com:22/alice/demo.git"))
    assert_true(!body.contains("forged.example"))
  })
}
