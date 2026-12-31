///|
test "public browser assets use immutable caching" {
  assert_eq(
    asset_cache_control("custom-elements.js"),
    "public, max-age=31536000, immutable",
  )
  assert_eq(
    asset_cache_control("custom-elements-Cba53Qon.js"),
    "public, max-age=31536000, immutable",
  )
  assert_eq(
    asset_content_type("m-plus-code-latin-latin-abc.woff2"),
    "font/woff2",
  )
  assert_eq(asset_content_type("fallback.woff"), "font/woff")
}

///|
async test "does not serve vite manifest as public asset" {
  @async.with_task_group(group => {
    let app = @moonback.App(
      Module(ctx => {
        ctx.mount(
          "/\{@domain.PUBLIC_ASSETS_OWNER}",
          App(
            Module(assets => {
              assets.add_middleware(
                static_assets(root=@http_test.test_assets_root),
              )
            }),
          ),
        )
      }),
    )
    defer app.close()
    let server = @moonback.listen(port=0)
    let task = group.spawn(() => app.serve(server))
    defer task.cancel()
    let port = server.local_addr().port.to_int()
    let (get_response, _) = @http.get(
      "http://127.0.0.1:\{port}/assets/.vite/manifest.json",
    )
    assert_eq(get_response.code, 404)
    let head_response = @http_test.http_head(
      port, "/assets/.vite/manifest.json",
    )
    assert_eq(head_response.code, 404)
  })
}
