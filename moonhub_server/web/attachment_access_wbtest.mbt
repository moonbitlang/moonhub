///|
async test "API dumps inline images and browser reads inherit repository permissions" {
  let root = @fs.tmpdir(prefix="moonhub-attachments-")
  defer @fs.remove(root, recursive=true)
  @web_testkit.with_server(app_module, repo_root=root, (port, pool, sessions) => {
    let alice_cookie = sessions.alice
    let bob_cookie = sessions.bob
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, alice, "images", "write", 1)
    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jWZkAAAAASUVORK5CYII="
    let (missing, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues/999/comment",
      write,
      Some({ "body": "![pixel](data:image/png;base64,\{png})" }),
      prefix="/-/api/v1",
    )
    assert_eq(missing, 404)
    assert_eq(@db_test.attachment_count(pool), 0)
    let (created, json) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues",
      write,
      Some({
        "title": "Image issue",
        "description": "![pixel](data:image/png;base64,\{png})",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    guard json is { "description": String(description), .. } else {
      fail("missing converted description")
    }
    assert_false(description.contains("data:"))
    let images = @attachments.image_links(description)
    assert_eq(images.length(), 1)
    let client = @http.ClientConnection("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client
      ..request(Get, images[0].url, extra_headers={
        "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
      })
      .end_request()
    assert_eq(response.code, 200)
    assert_eq(response.headers.get("content-type"), Some("image/png"))
    assert_eq(response.headers.get("cache-control"), Some("private, no-store"))
    assert_true(client.read_all().length() > 20)
    let (denied, _) = @http_test.http_get_path_with_cookie(
      port,
      images[0].url,
      bob_cookie,
    )
    assert_eq(denied.code, 404)
    let (detail, html) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/issues/1", alice_cookie,
    )
    assert_eq(detail.code, 200)
    assert_true(html.contains("<img src=\"\{images[0].url}\""))
    let (commented, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues/1/comment",
      write,
      Some({ "body": description }),
      prefix="/-/api/v1",
    )
    assert_eq(commented, 200)
    assert_eq(@db_test.linked_attachment_count(pool), 2)
    let (invalid, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues",
      write,
      Some({
        "title": "Bad image",
        "description": "![bad](data:image/svg+xml;base64,AAAA)",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    let (cross_repo, _) = @http_test.api_request(
      port,
      "/repos/alice/public/issues",
      write,
      Some({ "title": "Leak", "description": description }),
      prefix="/-/api/v1",
    )
    assert_eq(cross_repo, 400)
    let (_, form) = @http_test.http_get_path_with_cookie(
      port, "/alice/demo/issues/new", alice_cookie,
    )
    let csrf = @http_test.extract_attr(form, "name=\"csrf_token\"", "value=\"")
    let forged = client
      ..request(Post, "/alice/demo/attachments", extra_headers={
        "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
      })
      ..write(@utf8.encode("bad"))
      .end_request()
    assert_eq(forged.code, 403)
    ignore(client.read_all())
    let file_upload = client
      ..request(Post, "/alice/demo/attachments?filename=diagram.svg", extra_headers={
        "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
        "X-CSRF-Scope": "issues",
        "X-CSRF-Token": csrf,
      })
      ..write(@utf8.encode("<svg></svg>"))
      .end_request()
    assert_eq(file_upload.code, 200)
    let uploaded = @json.parse(client.text.read_all())
    guard uploaded is { "url": String(url), "markdown": String(markdown), .. } else {
      fail("missing attachment metadata")
    }
    assert_eq(markdown, "[diagram.svg](\{url})")
    let downloaded = client
      ..request(Get, url, extra_headers={
        "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
      })
      .end_request()
    assert_eq(downloaded.code, 200)
    assert_eq(
      downloaded.headers.get("content-type"),
      Some("application/octet-stream"),
    )
    assert_eq(downloaded.headers.get("x-content-type-options"), Some("nosniff"))
    assert_true(
      downloaded.headers
      .get("content-disposition")
      .unwrap()
      .has_prefix("attachment;"),
    )
    assert_eq(client.text.read_all(), "<svg></svg>")
    assert_eq(@db_test.issue_count(pool), 1)
  })
}
