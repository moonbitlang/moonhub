///|
async test "repository tokens restrict scope and stop working after parent revocation" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, alice, "issuer", "write", 1)
    let parent_id = @identity.access_tokens(pool, alice)[0].id
    let read = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let route = "/repos/alice/demo/access-tokens"
    let body : Json = {
      "name": "automation",
      "permission": "write",
      "minutes": "60",
    }
    assert_eq(api_test_request(port, route, read, Some(body)).0, 403)
    let (status, issued) = api_test_request(port, route, write, Some(body))
    assert_eq(status, 200)
    guard issued
      is {
        "token": String(child),
        "permission": String("write"),
        "repository": String("alice/demo"),
        "id": String(_),
        "expires_at": String(_),
        ..
      } else {
      fail("issuance response lacks required fields")
    }
    assert_true(@identity.valid_repository_token(child))
    assert_eq(api_test_request(port, "/repos/alice/demo", child, None).0, 200)
    assert_eq(
      api_test_request(
        port,
        "/repos/alice/demo/file?path=README.md",
        child,
        None,
      ).0,
      200,
    )
    assert_eq(
      api_test_request(port, "/repos/alice/demo/mrs", child, None).0,
      200,
    )
    assert_eq(api_test_request(port, "/repos/alice/public", child, None).0, 404)
    assert_eq(
      api_test_request(
        port,
        "/repos/alice/public/issues",
        child,
        Some({ "title": "outside" }),
      ).0,
      404,
    )
    assert_eq(api_test_request(port, "/user", child, None).0, 401)
    assert_eq(
      api_test_request(port, "/repos/alice/demo/branch-protection", child, None).0,
      401,
    )
    assert_eq(
      api_test_request(port, "/repos/alice/demo/runs", child, Some({})).0,
      401,
    )
    assert_eq(api_test_request(port, route, child, Some(body)).0, 401)
    let (status, issue) = api_test_request(
      port,
      "/repos/alice/demo/issues",
      child,
      Some({ "title": "Delegated issue" }),
    )
    assert_eq(status, 200)
    assert_true(issue is { "number": String("1"), .. })
    assert_eq(
      api_test_request(
        port,
        "/repos/alice/demo/issues/1/comment",
        child,
        Some({ "body": "Delegated comment" }),
      ).0,
      200,
    )
    @identity.revoke_access_token(pool, alice, parent_id)
    assert_eq(
      api_test_request(port, "/repos/alice/demo/issues", child, None).0,
      401,
    )
    assert_eq(
      api_test_request(
        port,
        "/repos/alice/demo/issues/1/comment",
        child,
        Some({ "body": "Must never be posted" }),
      ).0,
      401,
    )
  })
}

///|
async test "delegated issue writes recheck parent revocation after the request body" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let parent = @identity.create_access_token(
      pool, alice, "issuer", "write", 1,
    )
    let parent_id = @identity.access_tokens(pool, alice)[0].id
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let child = @identity.issue_repository_token(
      pool, parent, repo, "agent", "write", 20L,
    )
    let authenticated = @async.Semaphore(1, initial_value=0)
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        // Wait until the server authenticates the child before releasing the body.
        while @identity.access_tokens(pool, alice)
              .iter()
              .find_first(token => token.id == child.id)
              .bind(token => token.last_used_at)
              is None {
          @async.sleep(10)
        }
        authenticated.release()
      })
      let (response, _) = @web_testkit.partial_body_request(
        port,
        "/-/api/v1/repos/alice/demo/issues",
        "{\"title\":\"must not be created\"}",
        {
          "Content-Type": "application/json",
          "Authorization": "Bearer " + child.token,
        },
        authenticated,
        () => @identity.revoke_access_token(pool, alice, parent_id),
      )
      assert_eq(response.code, 401)
    })
    let read = @identity.create_access_token(
      pool, alice, "inspector", "read", 1,
    )
    let (_, issues) = api_test_request(
      port,
      "/repos/alice/demo/issues",
      read,
      None,
    )
    assert_true(issues is { "items": [], .. })
  })
}
