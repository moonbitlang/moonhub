///|
async test "API dumps inline images and browser reads inherit repository permissions" {
  @web_testkit.with_repository_test_app((
    port,
    pool,
    _,
    alice_cookie,
    bob_cookie,
  ) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, alice, "images", "write", 1)
    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jWZkAAAAASUVORK5CYII="
    let (missing, _) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/issues/999/comment",
      write,
      Some({ "body": "![pixel](data:image/png;base64,\{png})" }),
      prefix="/-/api/v1",
    )
    assert_eq(missing, 404)
    assert_eq(
      pool.with_client(client => {
        client.query_all("SELECT id FROM attachment").length()
      }),
      0,
    )
    let (created, json) = @web_testkit.api_request(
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
    let client = @http.Client("http://127.0.0.1:\{port}")
    defer client.close()
    let response = client.get(images[0].url, extra_headers={
      "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
    })
    assert_eq(response.code, 200)
    assert_eq(response.headers.get("content-type"), Some("image/png"))
    assert_eq(response.headers.get("cache-control"), Some("private, no-store"))
    assert_true(client.read_all().binary().length() > 20)
    let (denied, _) = @web_testkit.http_get_path_with_cookie(
      port,
      images[0].url,
      bob_cookie,
    )
    assert_eq(denied.code, 404)
    let (detail, html) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/1", alice_cookie,
    )
    assert_eq(detail.code, 200)
    assert_true(html.contains("<img src=\"\{images[0].url}\""))
    let (commented, _) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/issues/1/comment",
      write,
      Some({ "body": description }),
      prefix="/-/api/v1",
    )
    assert_eq(commented, 200)
    assert_eq(
      pool.with_client(client => {
        client
        .query_all("SELECT attachment_id FROM attachment_reference")
        .length()
      }),
      2,
    )
    let (invalid, _) = @web_testkit.api_request(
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
    let (cross_repo, _) = @web_testkit.api_request(
      port,
      "/repos/alice/public/issues",
      write,
      Some({ "title": "Leak", "description": description }),
      prefix="/-/api/v1",
    )
    assert_eq(cross_repo, 400)
    let (_, form) = @web_testkit.http_get_path_with_cookie(
      port, "/alice/demo/issues/new", alice_cookie,
    )
    let csrf = @web_testkit.extract_attr(
      form, "name=\"csrf_token\"", "value=\"",
    )
    let forged = client.post("/alice/demo/attachments", "bad", extra_headers={
      "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
    })
    assert_eq(forged.code, 403)
    ignore(client.read_all())
    let file_upload = client.post(
      "/alice/demo/attachments?filename=diagram.svg",
      "<svg></svg>",
      extra_headers={
        "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
        "X-CSRF-Scope": "issues",
        "X-CSRF-Token": csrf,
      },
    )
    assert_eq(file_upload.code, 200)
    let uploaded = @json.parse(client.read_all().text())
    guard uploaded is { "url": String(url), "markdown": String(markdown), .. } else {
      fail("missing attachment metadata")
    }
    assert_eq(markdown, "[diagram.svg](\{url})")
    let downloaded = client.get(url, extra_headers={
      "Cookie": "\{alice_cookie.name}=\{alice_cookie.value}",
    })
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
    assert_eq(client.read_all().text(), "<svg></svg>")
    assert_eq(
      pool.with_client(client => {
        client.query_all("SELECT id FROM issue").length()
      }),
      1,
    )
  })
}
