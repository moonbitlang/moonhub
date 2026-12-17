///|
async test "REST surfaces own their routes and reject the former aliases with independent error contracts" {
  @web_testkit.with_repository_test_app((port, pool, _, cookie, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "surface", "write", 1,
    )
    let ssh = @identity.create_access_token(
      pool, actor, "surface-ssh", "ssh", 1,
    )
    let admin = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "admin"),
      "surface-admin",
      "read",
      1,
    )
    // Cover each native route family, including former mixed-file routes.
    for
      path in [
        "/user", "/repos", "/user/ssh-keys", "/repos/alice/demo", "/repos/alice/demo/issues",
        "/repos/alice/demo/mrs", "/repos/alice/demo/runs", "/repos/alice/demo/schedules",
        "/repos/alice/demo/hooks", "/repos/alice/demo/variables", "/repos/alice/demo/secrets",
        "/repos/alice/demo/dependency-grants", "/repos/alice/demo/environments",
      ] {
      assert_eq(
        @web_testkit.api_request(
          port,
          path,
          if path == "/user/ssh-keys" {
            ssh
          } else if path == "/repos/alice/demo/dependency-grants" {
            admin
          } else {
            token
          },
          None,
          prefix="/-/api/v1",
        ).0,
        200,
        msg=path,
      )
      let (status, error) = @web_testkit.api_request(
        port,
        path,
        token,
        None,
        prefix="/api/v3",
      )
      assert_eq(status, 404, msg=path)
      assert_true(error is { "message": String(_), .. })
      assert_false(error.stringify().contains("\"error\""))
    }
    for
      (path, verb) in [
        ("/repos/alice/demo/check-runs", @http.Post),
        ("/repos/alice/demo/check-runs/1", @http.Patch),
        ("/repos/alice/demo/pulls/1", @http.Patch),
        ("/repos/alice/demo/commits/abc/check-runs", @http.Get),
        ("/repos/alice/demo/actions/runs/1/jobs", @http.Get),
        ("/repos/alice/demo/actions/runs/1/artifacts", @http.Get),
        ("/repos/alice/demo/actions/artifacts/1/zip", @http.Get),
        ("/repos/alice/demo/actions/workflows/build.yml/runs", @http.Get),
      ] {
      let (status, error) = @web_testkit.api_request(
        port,
        path,
        "",
        Some({}),
        verb~,
        prefix="/-/api/v1",
      )
      assert_eq(status, 404, msg=path)
      assert_true(error is { "error": { "code": "not_found", .. }, .. })
      let (status, error) = @web_testkit.api_request(
        port,
        path,
        "",
        Some({}),
        verb~,
        prefix="/api/v3",
      )
      assert_eq(status, 401, msg=path)
      assert_true(error is { "message": String(_), .. })
    }
    // Native writes must also remain unavailable with valid credentials in v3.
    for
      path in [
        "/repos", "/repos/alice/demo/runs", "/repos/alice/demo/schedules", "/repos/alice/demo/dispatches",
        "/repos/alice/demo/git/git-receive-pack",
      ] {
      assert_eq(
        @web_testkit.api_request(port, path, token, Some({}), prefix="/api/v3").0,
        404,
        msg=path,
      )
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/git/info/refs?service=git-receive-pack",
        token,
        None,
        prefix="/api/v3",
      ).0,
      404,
    )
    for prefix in ["/-/api/v1", "/api/v3"] {
      let (response, _) = @web_testkit.http_get_path_with_cookie(
        port,
        prefix + "/repos/alice/demo/releases",
        cookie,
      )
      assert_eq(response.code, if prefix == "/api/v3" { 404 } else { 401 })
      let (status, error) = @web_testkit.api_request(
        port,
        "/missing",
        token,
        None,
        prefix~,
      )
      assert_eq(status, 404)
      if prefix == "/api/v3" {
        assert_true(error is { "message": String(_), .. })
      } else {
        assert_true(error is { "error": { "code": "not_found", .. }, .. })
      }
    }
  })
}

///|
async test "system names reject HTTP resource creation while compatibility RPC and ordinary browser paths remain reachable" {
  @web_testkit.with_repository_test_app((port, pool, _, cookie, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "reserved-names", "write", 1,
    )
    for
      (owner, name) in [
        ("api", "v3"),
        ("api", "graphql"),
        ("twirp", "github.actions.results.api.v1.ArtifactService"),
        ("twirp", "github.actions.results.api.v1.CacheService"),
        ("assets", "demo"),
        ("-", "demo"),
      ] {
      let (status, error) = @web_testkit.api_request(
        port,
        "/repos",
        token,
        Some({ "owner": owner, "name": name }),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
      assert_true(
        error
        is {
          "error": { "code": "invalid_request", "message": String(message), .. },
          ..
        } &&
        message.contains("reserved"),
      )
      let (response, _) = @web_testkit.http_post_path_with_cookie(
        port,
        "/-/teams",
        "name_key=" + owner + "&display_name=Reserved",
        cookie,
      )
      assert_eq(response.code, 400)
    }
    pool.with_client(client => {
      assert_eq(
        (
          client
          .query_one(
            "SELECT count(*) n FROM team WHERE name_key IN ('api','twirp','assets','-')",
          )
          .get_name("n") : Int64),
        0L,
      )
      assert_eq(
        (
          client
          .query_one("SELECT count(*) n FROM repository_job")
          .get_name("n") : Int64),
        0L,
      )
    })
    assert_eq(
      @web_testkit.http_get_path_with_cookie(port, "/alice/demo", cookie).0.code,
      200,
    )
    assert_eq(@web_testkit.http_get_path(port, "/api/v3").0.code, 404)
    let client = @http.Client("http://127.0.0.1:" + port.to_string())
    defer client.close()
    // These remain protocol endpoints; browser authentication does not own them.
    for
      path in [
        "/twirp/github.actions.results.api.v1.ArtifactService/ListArtifacts", "/twirp/github.actions.results.api.v1.CacheService/GetCacheEntryDownloadURL",
      ] {
      let response = client.post(path, "{}", extra_headers={
        "Content-Type": "application/json",
      })
      assert_eq(response.code, 401)
      ignore(client.read_all())
    }
    let response = client.post("/api/graphql", "{}", extra_headers={
      "Content-Type": "application/json",
    })
    assert_eq(response.code, 422)
    assert_true(
      @json.parse(client.read_all().text()) is { "message": String(_), .. },
    )
  })
}

///|
async test "native release create upload publish uses native fields string IDs and native authorization" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let writer = @identity.create_access_token(
      pool, actor, "native-release", "write", 1,
    )
    let reader = @identity.create_access_token(
      pool, actor, "native-read", "read", 1,
    )
    let outsider = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "bob"),
      "outsider",
      "write",
      1,
    )
    let route = "/repos/alice/demo/releases"
    let body : Json = {
      "tag": "v-native",
      "target": @gitops.branch_sha(root + "/alice/demo.git", "master"),
      "title": "Native release",
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        reader,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        outsider,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      404,
    )
    let (status, created) = @web_testkit.api_request(
      port,
      route,
      writer,
      Some(body),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    guard created is { "id": String(id), "tag": "v-native", "draft": True, .. } else {
      fail("native release missing")
    }
    assert_false(created.stringify().contains("node_id"))
    assert_false(created.stringify().contains("/api/v3"))
    let (status, error) = @web_testkit.api_request(
      port,
      route,
      writer,
      Some(body),
      prefix="/-/api/v1",
    )
    assert_eq(status, 409)
    assert_true(error is { "error": { "code": "conflict", .. }, .. })
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        writer,
        Some({ "tag_name": "github-only" }),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    let client = @http.Client("http://127.0.0.1:" + port.to_string())
    defer client.close()
    let uploaded = client.post(
      "/-/api/v1" + route + "/" + id + "/assets?name=app.zip",
      "native asset",
      extra_headers={
        "Authorization": "Bearer " + writer,
        "Content-Type": "application/zip",
      },
    )
    assert_eq(uploaded.code, 200)
    assert_true(
      @json.parse(client.read_all().text())
      is { "id": String(_), "release_id": String(parent), "size": "12", .. } &&
      parent == id,
    )
    let (status, published) = @web_testkit.api_request(
      port,
      route + "/" + id + "/publish",
      writer,
      Some({ "latest": true }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(published is { "draft": False, "assets": Array([_]), .. })
    assert_eq(
      @web_testkit.api_request(
        port,
        route + "/" + id + "/publish",
        writer,
        Some({}),
        prefix="/api/v3",
      ).0,
      404,
    )
    // Compatibility reads retain numeric IDs, GitHub links and schema.
    let (status, compat) = @web_testkit.api_request(
      port,
      route + "/" + id,
      writer,
      None,
      prefix="/api/v3",
    )
    assert_eq(status, 200)
    assert_true(
      compat
      is {
        "id": Number(_, ..),
        "tag_name": "v-native",
        "upload_url": String(url),
        ..
      } &&
      url.contains("/api/v3/"),
    )
  })
}

///|
async test "native schedule settings accept repeated enable and disable" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "schedules", "execute", 1,
    )
    let path = "/repos/alice/demo/schedules"
    for enabled in [true, true, false] {
      let (status, result) = @web_testkit.api_request(
        port,
        path,
        token,
        Some({ "enabled": enabled }),
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      assert_true(result is { "ok": true, .. })
      let (status, settings) = @web_testkit.api_request(
        port,
        path,
        token,
        None,
        prefix="/-/api/v1",
      )
      assert_eq(status, 200)
      assert_true(
        settings is { "enabled": value, "last_error": Null, .. } &&
        value == ToJson::to_json(enabled),
      )
    }
  })
}
