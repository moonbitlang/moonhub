///|
async test "direct visits SSR and negotiated navigation share authorized page content" {
  @web_testkit.with_server(app_module, (port, _, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    for
      (path, cookie, expected) in [
        ("/alice/demo", alice, 200),
        ("/-/settings/profile", alice, 200),
        ("/workshop?tab=members", bob, 403),
        ("/workshop?tab=unknown", alice, 400),
        ("/missing", alice, 404),
      ] {
      let response = client
        ..request(Get, path, extra_headers={
          "Cookie": "\{cookie.name}=\{cookie.value}",
          "Accept": "application/vnd.moonhub.page+json",
        })
        .end_request()
      assert_eq(response.code, expected)
      assert_eq(
        response.headers.get("content-type"),
        Some("application/vnd.moonhub.page+json"),
      )
      assert_eq(response.headers.get("cache-control"), Some("no-store"))
      assert_true(response.headers.get("vary").unwrap_or("").contains("Accept"))
      let body = client.text.read_all()
      let page : @spa.Page = @json.from_json(@json.parse(body))
      assert_true(!page.body.is_empty())
      assert_true(!body.contains(cookie.value))
    }
    let (response, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo", alice,
    )
    assert_eq(response.code, 200)
    assert_true(html.has_prefix("<!DOCTYPE html>"))
    assert_true(html.contains("id=\"moonhub-page\""))
    assert_true(html.contains("id=\"moonhub-bootstrap\""))
    assert_true(html.contains("id=\"main-content\""))
    assert_true(html.contains("href=\"/alice/demo/issues\""))
    let marker = "id=\"moonhub-bootstrap\""
    let script = html[html.find(marker).unwrap():]
    let content = script[script.find(">").unwrap() + 1:]
    let json = content[:content.find("</script>").unwrap()].to_owned()
    let initial : @spa.Page = @json.from_json(@json.parse(json))
    assert_true(!initial.body.is_empty())
    assert_true(!json.contains("<"))
  })
}

///|
async test "Markdown preview uses repository context and retains CSRF checks" {
  @web_testkit.with_server(app_module, (port, _, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let (_, form) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/issues/new", alice,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client
      ..request(Post, "/alice/demo/markdown-preview", extra_headers={
        "Cookie": "\{alice.name}=\{alice.value}",
        "X-CSRF-Scope": "issues",
        "X-CSRF-Token": csrf,
      })
      ..write(@utf8.encode("See #34 and !12; `#56`"))
      .end_request()
    assert_eq(response.code, 200)
    assert_eq(response.headers.get("cache-control"), Some("no-store"))
    let html = client.text.read_all()
    assert_true(html.contains("href=\"/alice/demo/issues/34\""))
    assert_true(html.contains("href=\"/alice/demo/merge-requests/12\""))
    assert_true(html.contains("<code>#56</code>"))
    assert_false(html.contains("/issues/56"))
    let (_, form) = @http_test.http_get_path_with_cookie(
      port, "/bob/-/repositories/new", bob,
    )
    // A token from another form scope must not authorize preview.
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let denied = client
      ..request(Post, "/alice/demo/markdown-preview", extra_headers={
        "Cookie": "\{bob.name}=\{bob.value}",
        "X-CSRF-Scope": "issues",
        "X-CSRF-Token": csrf,
      })
      ..write(@utf8.encode("#34 !12"))
      .end_request()
    assert_eq(denied.code, 403)
    ignore(client.read_all())
  })
}
