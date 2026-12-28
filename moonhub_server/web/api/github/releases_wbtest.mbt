///|
async test "release REST authorization rejects wrong scopes and origin configuration before mutations" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let write = @identity.create_access_token(
      pool, alice, "release", "write", 1,
    )
    let read = @identity.create_access_token(
      pool, alice, "release-read", "read", 1,
    )
    let outsider = @identity.create_access_token(
      pool, bob, "outside", "write", 1,
    )
    let sha = @gitops.branch_sha(root + "/alice/demo.git", "master")
    let route = "/repos/alice/demo/releases"
    let body : Json = {
      "tag_name": "v1.2.3",
      "target_commitish": sha,
      "name": "Version <script>",
      "body": "notes",
      "draft": true,
    }
    assert_eq(
      @web_testkit.api_request(port, route, read, Some(body), prefix="/api/v3").0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        outsider,
        Some(body),
        prefix="/api/v3",
      ).0,
      404,
    )
    let (code, release) = @web_testkit.api_request(
      port,
      route,
      write,
      Some(body),
      prefix="/api/v3",
    )
    assert_eq(code, 201)
    guard release
      is {
        "id": Number(id, ..),
        "published_at": Null,
        "author": { "login": "alice", "node_id": "U_alice", .. },
        "draft": True,
        "target_commitish": String(target),
        "assets": Array(items),
        ..
      } else {
      fail("invalid draft release")
    }
    assert_eq(target, sha)
    assert_true(items.is_empty())
    let path = route + "/" + id.to_int64().to_string()
    let (uploaded, asset) = @web_testkit.api_request(
      port,
      path + "/assets?name=app.json",
      write,
      Some({}),
      prefix="/api/v3",
    )
    assert_eq(uploaded, 201)
    assert_true(
      asset
      is {
        "id": Number(_, ..),
        "size": Number(size, ..),
        "name": "app.json",
        "state": "uploaded",
        "browser_download_url": String(_),
        ..
      } &&
      size == 2.0,
    )
    let (status, detail) = @web_testkit.api_request(
      port,
      path,
      write,
      None,
      prefix="/api/v3",
    )
    assert_eq(status, 200)
    assert_true(detail is { "assets": [nested], .. } && nested == asset)
    assert_eq(
      @web_testkit.api_request(port, route, write, Some(body), prefix="/api/v3").0,
      409,
    )
  })
}

///|
async test "release asset metadata links to browser downloads with session authorization" {
  @web_testkit.with_repository_test_app(
    (port, pool, _, alice, bob) => {
      ignore(@db_test.make_repository_private(pool))
      let actor = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, actor, "release asset", "write", 1,
      )
      let origin = "http://127.0.0.1:\{port}"
      let route = "/repos/alice/demo/releases"
      let (created, draft) = @web_testkit.api_request(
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
      let (uploaded, asset) = @web_testkit.api_request(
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
      let (published, release) = @web_testkit.api_request(
        port,
        release_route,
        token,
        Some({ "draft": false }),
        verb=Patch,
        prefix="/api/v3",
      )
      assert_eq(published, 200)
      assert_true(release is { "assets": [nested], .. } && nested == asset)
      let (status, metadata) = @web_testkit.api_request(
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

///|
async test "real gh release commands create replace download publish and paginate through MoonHub" {
  guard @env.get_env_var("MOONHUB_RELEASE_GH") == Some("1") else { return }
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, alice, "gh release smoke", "write", 1,
    )
    let sha = @gitops.branch_sha(root + "/alice/demo.git", "master")
    @async.with_task_group(group => {
      let (stdin, writer) = @process.write_to_process()
      defer writer.close()
      group.spawn_bg(() => {
        writer.write(
          ({ "port": port, "token": token, "sha": sha } : Json).stringify(),
        )
        writer.close()
      })
      let (code, stdout, stderr) = @process.collect_output(
        "node",
        ["../scripts/release-gh-smoke.mjs"],
        stdin~,
      )
      assert_eq(code, 0, msg=stderr.text())
      assert_true(stdout.text().contains("\"publish\":true"))
    })
  })
}
