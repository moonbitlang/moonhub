///|
async test "release asset metadata links to browser downloads with session authorization" {
  @repo_test.with_repository_test_app(
    app_module,
    (port, pool, _, sessions) => {
      let alice = sessions.alice
      let bob = sessions.bob
      ignore(@db_test.make_repository_private(pool))
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "release asset", "write", 1,
      )
      let origin = "http://127.0.0.1:\{port}"
      let route = "/repos/alice/demo/releases"
      let (created, draft) = @http_test.api_request(
        port,
        route,
        token,
        Some({ "tag_name": "v1.2.3", "draft": true }),
        prefix="/api/v3",
      )
      assert_eq(created, 201)
      guard draft is { "id": Number(id, ..), .. } else {
        fail("expected a draft release ID")
      }
      let release_route = route + "/" + id.to_int64().to_string()
      let (uploaded, asset) = @http_test.api_request(
        port,
        release_route + "/assets?name=app.json",
        token,
        Some({}),
        prefix="/api/v3",
      )
      assert_eq(uploaded, 201)
      guard asset
        is {
          "id": Number(asset_id, ..),
          "url": String(api_url),
          "browser_download_url": String(browser_url),
          ..
        } else {
        fail("expected asset metadata with download links")
      }
      let id = asset_id.to_int64().to_string()
      let cookies : Map[@http.CaseInsensitiveString, String] = {
        "Cookie": "\{alice.name}=\{alice.value}",
      }
      let (download, body) = @http.get(browser_url, headers=cookies)
      assert_eq(download.code, 200)
      assert_eq(body.binary(), b"{}")
      assert_eq(
        browser_url,
        origin + "/alice/demo/releases/assets/" + id + "/download",
      )
      assert_eq(api_url, origin + "/api/v3" + route + "/assets/" + id)
      assert_eq(
        download.headers.get("content-type"),
        Some("application/octet-stream"),
      )
      assert_eq(download.headers.get("content-length"), Some("2"))
      assert_true(
        download.headers
        .get("content-disposition")
        .unwrap()
        .contains("filename*=UTF-8''app.json"),
      )
      assert_eq(
        download.headers.get("cache-control"),
        Some("private, no-store"),
      )
      let (denied, _) = @http.get(browser_url, headers={
        "Cookie": "\{bob.name}=\{bob.value}",
      })
      assert_eq(denied.code, 404)
      let (anonymous, _) = @http.get(browser_url)
      assert_eq(anonymous.code, 404)
      ignore(@db_test.make_repository_public(pool))
      let (draft_download, _) = @http.get(browser_url)
      assert_eq(draft_download.code, 404)
      ignore(@db_test.make_repository_private(pool))
      let (published, release) = @http_test.api_request(
        port,
        release_route,
        token,
        Some({ "draft": false }),
        verb=Patch,
        prefix="/api/v3",
      )
      assert_eq(published, 200)
      assert_true(release is { "assets": [nested], .. } && nested == asset)
      let (status, metadata) = @http_test.api_request(
        port,
        route + "/assets/" + id,
        token,
        None,
        prefix="/api/v3",
      )
      assert_eq(status, 200)
      assert_eq(metadata, asset)
      let (private_download, bytes) = @http.get(browser_url, headers=cookies)
      assert_eq(private_download.code, 200)
      assert_eq(bytes.binary(), b"{}")
      for
        url in [
          api_url,
          origin + "/api/v3/repos/alice/demo/release-assets/" + id + "/download",
        ] {
        let (response, bytes) = @http.get(url, headers={
          "Authorization": "Bearer " + token,
          "Accept": "application/octet-stream",
        })
        assert_eq(response.code, 200)
        assert_eq(bytes.binary(), b"{}")
      }
      ignore(@db_test.make_repository_public(pool))
      let (public_download, bytes) = @http.get(browser_url)
      assert_eq(public_download.code, 200)
      assert_eq(bytes.binary(), b"{}")
    },
    release_origin="",
  )
}
