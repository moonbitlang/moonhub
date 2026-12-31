///|
async test "serves browser assets from mounted assets app" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      @browser_test.browser_app_module(
        @repository_views.index_module, @repository_views.repo_browser_module,
      ),
      config=@web_testkit.test_app_config(group),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.local_addr().port.to_int()
    let html = @browser_test.rendered_commit_page(port)
    assert_false(html.contains("fonts.googleapis.com"))
    assert_false(html.contains("fonts.gstatic.com"))
    let stylesheet_path = @http_test.extract_attr(
      html, "<link rel=\"stylesheet\"", "href=\"",
    )
    let (stylesheet_response, stylesheet_body) = @http.get(
      "http://127.0.0.1:\{port}\{stylesheet_path}",
    )
    assert_eq(stylesheet_response.code, 200)
    assert_true(
      stylesheet_response.headers.get("content-type")
      is Some("text/css; charset=utf-8"),
    )
    let stylesheet_text = stylesheet_body.text()
    assert_true(stylesheet_text.contains(".site-header"))
    let font_prefix = "/assets/m-plus-code-latin-vietnamese-"
    let font_start = stylesheet_text.find(font_prefix).unwrap()
    let font_end = font_start +
      stylesheet_text[font_start:].find(".woff2").unwrap() +
      6
    let font_url = stylesheet_text[font_start:font_end].to_owned()
    let (font_response, font_body) = @http.get(
      "http://127.0.0.1:\{port}\{font_url}",
    )
    assert_eq(font_response.code, 200)
    assert_true(font_response.headers.get("content-type") is Some("font/woff2"))
    assert_true(
      font_response.headers.get("cache-control")
      is Some("public, max-age=31536000, immutable"),
    )
    assert_true(font_body.binary().has_prefix(b"wOF2"))
    let asset_path = @web_assets.vite_manifest_entry_path(
      @web_assets.load_entry_to_asset_path_map(
        @fs.realpath(@http_test.test_assets_root),
      ),
      "src/custom-elements.tsx",
    )
    assert_true(html.contains(asset_path))
    let (response, body) = @http.get("http://127.0.0.1:\{port}\{asset_path}")
    assert_eq(response.code, 200)
    assert_true(
      response.headers.get("content-type")
      is Some("text/javascript; charset=utf-8"),
    )
    assert_true(
      response.headers.get("cache-control")
      is Some("public, max-age=31536000, immutable"),
    )
    assert_true(body.text().contains("moonhub-commit-diff"))
    assert_true(body.text().contains("moonhub-file-view"))
  })
}

///|
async test "serves browser assets from configured absolute path" {
  let repo_root = @fs.realpath(@web_testkit.test_repo_root)
  let assets_root = @fs.realpath(@http_test.test_assets_root)
  @async.with_task_group(group => {
    let app = @moonback.App(
      @browser_test.browser_app_module(
        @repository_views.index_module, @repository_views.repo_browser_module,
      ),
      config=@web_testkit.test_app_config(group, repo_root~, assets_root~),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.local_addr().port.to_int()
    let html = @browser_test.rendered_commit_page(port)
    let asset_path = @web_assets.vite_manifest_entry_path(
      @web_assets.load_entry_to_asset_path_map(
        @fs.realpath(@http_test.test_assets_root),
      ),
      "src/custom-elements.tsx",
    )
    assert_true(html.contains(asset_path))
    let (response, body) = @http.get("http://127.0.0.1:\{port}\{asset_path}")
    assert_eq(response.code, 200)
    assert_true(body.text().contains("moonhub-file-view"))
  })
}
