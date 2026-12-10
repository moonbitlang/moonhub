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
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        read,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    let (status, issued) = @web_testkit.api_request(
      port,
      route,
      write,
      Some(body),
      prefix="/-/api/v1",
    )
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
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo",
        child,
        None,
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/file?path=README.md",
        child,
        None,
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/mrs",
        child,
        None,
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/public",
        child,
        None,
        prefix="/-/api/v1",
      ).0,
      404,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/public/issues",
        child,
        Some({ "title": "outside" }),
        prefix="/-/api/v1",
      ).0,
      404,
    )
    assert_eq(
      @web_testkit.api_request(port, "/user", child, None, prefix="/-/api/v1").0,
      401,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/branch-protection",
        child,
        None,
        prefix="/-/api/v1",
      ).0,
      401,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/runs",
        child,
        Some({}),
        prefix="/-/api/v1",
      ).0,
      401,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        route,
        child,
        Some(body),
        prefix="/-/api/v1",
      ).0,
      401,
    )
    let (status, issue) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/issues",
      child,
      Some({ "title": "Delegated issue" }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(issue is { "number": String("1"), .. })
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/issues/1/comment",
        child,
        Some({ "body": "Delegated comment" }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    @identity.revoke_access_token(pool, alice, parent_id)
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/issues",
        child,
        None,
        prefix="/-/api/v1",
      ).0,
      401,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        "/repos/alice/demo/issues/1/comment",
        child,
        Some({ "body": "Must never be posted" }),
        prefix="/-/api/v1",
      ).0,
      401,
    )
  })
}

///|
async fn partial_authenticated_api_request(
  port : Int32,
  pool : @database.Database,
  actor : @domain.CurrentUser,
  token : String,
  token_id : Int64,
  path : String,
  body : String,
  while_reading : async () -> Unit,
) -> Int32 {
  let authenticated = @async.Semaphore(1, initial_value=0)
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      // Observe authentication before letting the server receive the full body.
      while @identity.access_tokens(pool, actor)
            .iter()
            .find_first(token => token.id == token_id)
            .bind(token => token.last_used_at)
            is None {
        @async.sleep(10)
      }
      authenticated.release()
    })
    let (response, _) = @web_testkit.partial_body_request(
      port,
      path,
      body,
      { "Content-Type": "application/json", "Authorization": "Bearer " + token },
      authenticated,
      while_reading,
    )
    response.code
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
    assert_eq(
      partial_authenticated_api_request(
        port,
        pool,
        alice,
        child.token,
        child.id,
        "/-/api/v1/repos/alice/demo/issues",
        "{\"title\":\"must not be created\"}",
        () => @identity.revoke_access_token(pool, alice, parent_id),
      ),
      401,
    )
    let read = @identity.create_access_token(
      pool, alice, "inspector", "read", 1,
    )
    let (_, issues) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/issues",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(issues is { "items": [], .. })
  })
}

///|
async test "delegated issue edits recheck site administrator access before writing" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let writer = @identity.create_access_token(
      pool, alice, "writer", "write", 1,
    )
    let issue = "/repos/alice/demo/issues/1"
    let (status, _) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/issues",
      writer,
      Some({ "title": "Original title" }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)

    let admin = @identity.active_user_by_name(pool, "admin")
    pool.with_client(client => {
      ignore(
        client.execute(
          "INSERT INTO team_member(team_id,user_id,role) VALUES (1,?,'member')",
          params=[admin.id],
        ),
      )
    })
    let parent = @identity.create_access_token(
      pool, admin, "issuer", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let child = @identity.issue_repository_token(
      pool, parent, repo, "agent", "write", 20L,
    )
    assert_eq(
      partial_authenticated_api_request(
        port,
        pool,
        admin,
        child.token,
        child.id,
        "/-/api/v1" + issue + "/edit",
        "{\"title\":\"Changed title\",\"edit_version\":\"1\"}",
        () => {
          pool.with_client(client => {
            ignore(
              client.execute("UPDATE \"user\" SET is_site_admin=0 WHERE id=?", params=[
                admin.id,
              ]),
            )
          })
        },
      ),
      403,
    )
    let (_, result) = @web_testkit.api_request(
      port,
      issue,
      writer,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      result is { "issue": { "title": String("Original title"), .. }, .. },
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        issue + "/comment",
        child.token,
        Some({ "body": "Still a member" }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
  })
}
