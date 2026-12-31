///|
async test "release REST authorization rejects wrong scopes and origin configuration before mutations" {
  @repo_test.with_repository_test_app(github_test_module, (port, pool, root, _) => {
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
      @http_test.api_request(port, route, read, Some(body), prefix="/api/v3").0,
      403,
    )
    assert_eq(
      @http_test.api_request(
        port,
        route,
        outsider,
        Some(body),
        prefix="/api/v3",
      ).0,
      404,
    )
    let (code, release) = @http_test.api_request(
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
    let (uploaded, asset) = @http_test.api_request(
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
    let (status, detail) = @http_test.api_request(
      port,
      path,
      write,
      None,
      prefix="/api/v3",
    )
    assert_eq(status, 200)
    assert_true(detail is { "assets": [nested], .. } && nested == asset)
    assert_eq(
      @http_test.api_request(port, route, write, Some(body), prefix="/api/v3").0,
      409,
    )
  })
}

///|
async test "real gh release commands create replace download publish and paginate through MoonHub" {
  guard @env.get_env_var("MOONHUB_RELEASE_GH") == Some("1") else { return }
  @repo_test.with_repository_test_app(github_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, alice, "gh release smoke", "write", 1,
    )
    let sha = @gitops.branch_sha(root + "/alice/demo.git", "master")
    @async.with_task_group(group => {
      let (stdin, writer) = @process.write_to_process()
      defer stdin.close()
      defer writer.close()
      group.spawn_bg(() => {
        writer.text.write(
          ({ "port": port, "token": token, "sha": sha } : Json).stringify(),
        )
        writer.close()
      })
      let stdout_result = @process.run(
        "node",
        ["../scripts/release-gh-smoke.mjs"],
        stdin=Shared(stdin),
        stdout=Collect,
        stderr=Collect,
      )
      let code = stdout_result.exit_code
      assert_eq(code, 0, msg=stdout_result.stderr_text())
      assert_true(stdout_result.stdout_text().contains("\"publish\":true"))
    })
  })
}
