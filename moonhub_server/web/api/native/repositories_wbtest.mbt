///|
async test "repository API creates through namespace authorization and reports provisioning" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let bob_write = @identity.create_access_token(pool, bob, "bob", "write", 1)
    let bob_read = @identity.create_access_token(
      pool, bob, "bob-read", "read", 1,
    )
    let request : Json = { "owner": "alice", "name": "hello-moon" }
    let (anonymous, _) = @http_test.api_request(
      port,
      "/repos",
      "",
      Some(request),
      prefix="/-/api/v1",
    )
    assert_eq(anonymous, 401)
    let (read_only, _) = @http_test.api_request(
      port,
      "/repos",
      read,
      Some(request),
      prefix="/-/api/v1",
    )
    assert_eq(read_only, 403)
    let (outsider, _) = @http_test.api_request(
      port,
      "/repos",
      bob_write,
      Some(request),
      prefix="/-/api/v1",
    )
    assert_eq(outsider, 403)
    let (unknown_owner, _) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some({ "owner": "nobody", "name": "hello-moon" }),
      prefix="/-/api/v1",
    )
    assert_eq(unknown_owner, 404)
    for visibility in (["internal", null, false] : Array[Json]) {
      let (status, error) = @http_test.api_request(
        port,
        "/repos",
        write,
        Some({
          "owner": "alice",
          "name": "hello-moon",
          "visibility": visibility,
        }),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
      assert_true(error is { "error": { "code": "invalid_request", .. }, .. })
    }
    let (unknown_field, _) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some({ "owner": "alice", "name": "hello-moon", "source_url": "ssh://x/y" }),
      prefix="/-/api/v1",
    )
    assert_eq(unknown_field, 400)
    let (created, json) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some(request),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    assert_true(
      json
      is {
        "full_name": String("alice/hello-moon"),
        "visibility": String("private"),
        "state": String("pending"),
        "default_branch": Null,
        "clone_url": Null,
        ..
      },
    )
    let (duplicate, _) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some(request),
      prefix="/-/api/v1",
    )
    assert_eq(duplicate, 400)
    // A pending private repository is visible only to namespace managers.
    let (hidden, _) = @http_test.api_request(
      port,
      "/repos/alice/hello-moon",
      bob_read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(hidden, 404)
    let (pending, json) = @http_test.api_request(
      port,
      "/repos/alice/hello-moon",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(pending, 200)
    assert_true(json is { "state": String("pending"), .. })
    ignore(@db_test.start_repository_jobs(pool))
    let (running, json) = @http_test.api_request(
      port,
      "/repos/alice/hello-moon",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(running, 200)
    assert_true(
      json is { "state": String("running"), "default_branch": Null, .. },
    )
    assert_true(@repository.run_next_repository_job(pool, root, None))
    let (ready, json) = @http_test.api_request(
      port,
      "/repos/alice/hello-moon",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(ready, 200)
    assert_true(
      json is { "state": String("ready"), "default_branch": String("main"), .. },
    )
    let (still_hidden, _) = @http_test.api_request(
      port,
      "/repos/alice/hello-moon",
      bob_read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(still_hidden, 404)
    @repository.save_ssh_endpoint(
      pool,
      @identity.active_user_by_name(pool, "admin"),
      @repository.no_ssh_address_config,
      "git.example.test",
      "2222",
    )
    // Organization namespaces use the same owner/admin rule.
    let (org, json) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some({ "owner": "workshop", "name": "tools", "visibility": "public" }),
      prefix="/-/api/v1",
    )
    assert_eq(org, 200)
    assert_true(
      json
      is {
        "full_name": String("workshop/tools"),
        "visibility": String("public"),
        "clone_url": String(
          "ssh://git@git.example.test:2222/workshop/tools.git",
        ),
        ..
      },
    )
    ignore(@db_test.fail_running_jobs(pool))
    let (failed, json) = @http_test.api_request(
      port,
      "/repos/workshop/tools",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(failed, 200)
    assert_true(json is { "state": String("failed"), .. })
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/workshop/tools",
        bob_read,
        None,
        prefix="/-/api/v1",
      ).0,
      404,
    )
    let (squad, _) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some({ "owner": "squad", "name": "tools" }),
      prefix="/-/api/v1",
    )
    assert_eq(squad, 403)
    let output_result = @process.run(
      "git",
      ["init", "--bare", "--initial-branch=main", "\{root}/alice/public.git"],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = output_result.exit_code
    assert_eq(code, 0, msg=output_result.stdout_text())
    let (existing, json) = @http_test.api_request(
      port,
      "/repos/alice/public",
      bob_read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(existing, 200)
    assert_true(
      json is { "state": String("ready"), "visibility": String("public"), .. },
    )
  })
}

///|
async test "repository listing filters by namespace and keeps private repositories scoped" {
  @web_testkit.with_server(native_test_module, (port, pool, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let alice_read = @identity.create_access_token(
      pool, alice, "repo-list", "read", 1,
    )
    let bob_read = @identity.create_access_token(
      pool, bob, "repo-list", "read", 1,
    )
    let (status, all) = @http_test.api_request(
      port,
      "/repos?page=1",
      alice_read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      all is { "items": Array(items), "has_more": False, .. } &&
      items.contains(Json("alice/demo")),
    )
    let (status, namespace_response) = @http_test.api_request(
      port,
      "/repos?namespace=alice&page=1",
      alice_read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      namespace_response is { "items": Array(items), .. } &&
      items.contains(Json("alice/demo")) &&
      items.all(item => item is String(name) && name.has_prefix("alice/")),
    )
    let (status, filtered) = @http_test.api_request(
      port,
      "/repos?namespace=bob&page=1",
      alice_read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(filtered is { "items": Array(items), .. } && items.is_empty())
    let (status, bob_repos) = @http_test.api_request(
      port,
      "/repos?page=1",
      bob_read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      bob_repos is { "items": Array(items), .. } &&
      !items.contains(Json("alice/demo")) &&
      items.contains(Json("alice/public")),
    )
    for i in 0..<50 {
      ignore(@db_test.seed_named_repository(pool, "test-" + i.to_string()))
    }
    let (_, first) = @http_test.api_request(
      port,
      "/repos?namespace=alice",
      alice_read,
      None,
      prefix="/-/api/v1",
    )
    let (_, next) = @http_test.api_request(
      port,
      "/repos?namespace=alice&page=2",
      alice_read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      first is { "items": Array(first_items), "has_more": True, .. } &&
      next is { "items": Array(next_items), "has_more": False, .. } &&
      first_items.length() == 50 &&
      next_items.length() == 2 &&
      next_items.all(item => !first_items.contains(item)),
    )
  })
}

///|
async test "repository metadata resolves literal names and reads the Git default branch" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let (invalid, _) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some({ "owner": "alice", "name": "../invalid" }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    let (created, json) = @http_test.api_request(
      port,
      "/repos",
      write,
      Some({ "owner": "alice", "name": "docs.git" }),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    assert_true(json is { "full_name": String("alice/docs.git"), .. })
    assert_true(@repository.run_next_repository_job(pool, root, None))
    let (ready, json) = @http_test.api_request(
      port,
      "/repos/alice/docs.git",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(ready, 200)
    assert_true(
      json is { "state": String("ready"), "default_branch": String("main"), .. },
    )
    let dir = "\{root}/alice/demo.git"
    ignore(
      @gitops.run_git(dir, ["symbolic-ref", "HEAD", "refs/heads/release/stable"]),
    )
    let (viewed, json) = @http_test.api_request(
      port,
      "/repos/alice/demo",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(viewed, 200)
    assert_true(json is { "default_branch": String("release/stable"), .. })
  })
}

///|
async test "repository creation requires a write token at the job insert" {
  let started = @async.Semaphore(1, initial_value=0)
  @web_testkit.with_server(
    native_test_module,
    (port, pool, _) => {
      let alice = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, alice, "write", "write", 1,
      )
      let id = @identity.access_tokens(pool, alice)[0].id
      let payload : Json = { "owner": "alice", "name": "queued-repo" }
      let status = partial_authenticated_api_request(
        port,
        started,
        token,
        "/-/api/v1/repos",
        payload.stringify(),
        () => @identity.revoke_access_token(pool, alice, id),
      )
      assert_eq(status, 401)
      let vis_token = @identity.create_access_token(
        pool, alice, "write-vis", "write", 1,
      )
      let vis_id = @identity.access_tokens(pool, alice).filter(t => {
          t.name == "write-vis"
        })[0].id
      assert_eq(
        partial_authenticated_api_request(
          port,
          started,
          vis_token,
          "/-/api/v1/repos/alice/demo/visibility",
          ({ "visibility": "public" } : Json).stringify(),
          () => @identity.revoke_access_token(pool, alice, vis_id),
        ),
        401,
      )
      assert_false(
        @repository.can_read_repository(pool, None, {
          owner: "alice",
          name: "demo",
        }),
      )
      let read = @identity.create_access_token(pool, alice, "read", "read", 1)
      assert_eq(
        @http_test.api_request(
          port,
          "/repos/alice/queued-repo",
          read,
          None,
          prefix="/-/api/v1",
        ).0,
        404,
      )
    },
    body_read_started=started,
  )
}

///|
async test "repository visibility API switches private and public with manager authorization" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let bob_read = @identity.create_access_token(
      pool, bob, "bob-read", "read", 1,
    )
    let bob_write = @identity.create_access_token(
      pool, bob, "bob-write", "write", 1,
    )
    let post = async fn(token, body : Json) {
      @http_test.api_request(
        port,
        "/repos/alice/demo/visibility",
        token,
        Some(body),
        prefix="/-/api/v1",
      )
    }
    let view = async fn(token) {
      @http_test.api_request(
        port,
        "/repos/alice/demo",
        token,
        None,
        prefix="/-/api/v1",
      ).0
    }
    let pub_body : Json = { "visibility": "public" }
    let priv_body : Json = { "visibility": "private" }
    assert_eq(post("", pub_body).0, 401)
    assert_eq(post(read, pub_body).0, 403)
    assert_eq(post(bob_write, pub_body).0, 404)
    for
      bad in (
        [
          { "visibility": "internal" },
          { "visibility": "public", "extra": true },
        ] : Array[Json]) {
      let (status, error) = post(write, bad)
      assert_eq(status, 400)
      assert_true(error is { "error": { "code": "invalid_request", .. }, .. })
    }
    assert_eq(view(bob_read), 404)
    let (status, json) = post(write, pub_body)
    assert_eq(status, 200)
    assert_true(
      json
      is {
        "full_name": String("alice/demo"),
        "visibility": String("public"),
        "state": String("ready"),
        ..
      },
    )
    assert_eq(view(bob_read), 200)
    assert_eq(post(write, pub_body).0, 200)
    ignore(@db_test.set_bob_role(pool, "member"))
    assert_eq(post(bob_write, priv_body).0, 403)
    let (reverted, json) = post(write, priv_body)
    assert_eq(reverted, 200)
    assert_true(json is { "visibility": String("private"), .. })
    assert_false(
      @repository.can_read_repository(pool, None, {
        owner: "alice",
        name: "demo",
      }),
    )
  })
}
