///|
async test "MCP repository tools share namespace permissions and provisioning metadata" {
  @repo_test.with_repository_test_app(mcp_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let write = @identity.create_access_token(pool, alice, "writer", "write", 1)
    let outsider = @identity.create_access_token(
      pool, bob, "outside", "write", 1,
    )
    @repository.save_ssh_endpoint(
      pool,
      @identity.active_user_by_name(pool, "admin"),
      @repository.no_ssh_address_config,
      "git.example.test",
      "2222",
    )
    let create = "moonhub_create_repository"
    let view = "moonhub_get_repository"
    let args : Map[String, Json] = { "repository": Json("alice/mcp-demo") }
    assert_eq(mcp_tool(port, read, create, args).0, 403)
    let (status, denied) = mcp_tool(port, outsider, create, args)
    assert_eq(status, 200)
    assert_true(denied is { "result": { "isError": True, .. }, .. })
    assert_eq(
      mcp_tool(port, write, create, {
        "repository": Json("alice/mcp-demo"),
        "source_url": Json("ssh://git.example.test/alice/other.git"),
      }).0,
      200,
    )
    let (status, created) = mcp_tool(port, write, create, args)
    assert_eq(status, 200)
    assert_true(
      created
      is {
        "result": {
          "structuredContent": {
            "full_name": String("alice/mcp-demo"),
            "visibility": String("private"),
            "state": String("pending"),
            "default_branch": Null,
            "clone_url": String(
              "ssh://git@git.example.test:2222/alice/mcp-demo.git",
            ),
            ..
          },
          "isError": False,
          ..
        },
        ..
      },
    )
    let (_, pending) = mcp_tool(port, read, view, args)
    assert_true(
      pending
      is {
        "result": {
          "structuredContent": { "state": String("pending"), .. },
          ..
        },
        ..
      },
    )
    assert_true(@repository.run_next_repository_job(pool, root, None))
    let (_, ready) = mcp_tool(port, read, view, args)
    assert_true(
      ready
      is {
        "result": {
          "structuredContent": {
            "state": String("ready"),
            "default_branch": String("main"),
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, hidden) = mcp_tool(port, outsider, view, args)
    assert_true(hidden is { "result": { "isError": True, .. }, .. })
  })
}

///|
async test "MCP repository content tools all support read tokens" {
  @repo_test.with_repository_test_app(mcp_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let reader = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let outsider = @identity.create_access_token(
      pool, bob, "outsider", "read", 1,
    )
    let dir = root + "/alice/demo.git"
    let base = @gitops.branch_sha(dir, "master")
    ignore(
      @test_support.merge_test_commit(
        dir,
        "feature/review",
        base,
        "for review\n",
        preserve_files=true,
      ),
    )
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Read MR source", "", "feature/review", "master",
      false,
    )
    let sha = @collaboration.current_comparison(mr).source_sha
    let (_, waited) = mcp_tool(
      port,
      reader,
      "moonhub_wait_merge_request_checks",
      {
        "repository": Json("alice/demo"),
        "number": Json(mr.number.to_string()),
        "timeout": Json("1"),
        "sha": Json(mr.head_sha.unwrap()),
        "target": Json(mr.target),
      },
    )
    assert_true(
      waited
      is {
        "result": {
          "isError": False,
          "structuredContent": { "status": String("ready" | "blocked"), .. },
          ..
        },
        ..
      },
      msg=waited.stringify(),
    )
    let (_, stale) = mcp_tool(
      port,
      reader,
      "moonhub_wait_merge_request_checks",
      {
        "repository": Json("alice/demo"),
        "number": Json(mr.number.to_string()),
        "sha": Json(base),
        "target": Json("master"),
      },
    )
    assert_true(
      stale
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "code": String("stale_head"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    ignore(
      @gitops.run_git(dir, [
        "update-ref", "refs/heads/feature/review", base, sha,
      ]),
    )
    let tools : Array[(String, Map[String, Json])] = [
      ("moonhub_list_repository_branches", { "page": Json("1") }),
      ("moonhub_get_repository_tree", { "ref": Json(sha), "path": Json("src") }),
      (
        "moonhub_get_repository_file",
        { "ref": Json(sha), "path": Json("README.md") },
      ),
      ("moonhub_list_repository_commits", { "ref": Json(sha) }),
    ]
    for entry in tools {
      let (name, args) = entry
      args["repository"] = Json("alice/demo")
      let (status, response) = mcp_tool(port, reader, name, args)
      assert_eq(status, 200)
      guard response
        is {
          "result": {
            "isError": False,
            "structuredContent": Object(result),
            ..
          },
          ..
        } else {
        fail(response.stringify())
      }
      match name {
        "moonhub_get_repository_file" =>
          assert_eq(result.get("content"), Some(Json("for review\n")))
        "moonhub_list_repository_branches" =>
          assert_true(result.get("items") is Some(Array(_)))
        _ => assert_eq(result.get("sha"), Some(Json(sha)))
      }
      let (_, denied) = mcp_tool(port, outsider, name, args)
      assert_true(denied is { "result": { "isError": True, .. }, .. })
    }
  })
}

///|
async test "MCP visibility tool switches public and private with manager checks" {
  @repo_test.with_repository_test_app(mcp_test_module, (port, pool, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let write = @identity.create_access_token(pool, alice, "writer", "write", 1)
    let bob_write = @identity.create_access_token(
      pool, bob, "bob-write", "write", 1,
    )
    let set_vis = async fn(token, vis) {
      mcp_tool(port, token, "moonhub_set_repository_visibility", {
        "repository": Json("alice/demo"),
        "visibility": Json(vis),
      })
    }
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    assert_eq(set_vis(read, "public").0, 403)
    assert_true(
      set_vis(bob_write, "public").1
      is { "result": { "isError": True, .. }, .. },
    )
    let (status, opened) = set_vis(write, "public")
    assert_eq(status, 200)
    assert_true(
      opened
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "full_name": String("alice/demo"),
            "visibility": String("public"),
            "state": String("ready"),
            ..
          },
          ..
        },
        ..
      },
    )
    assert_true(@repository.can_read_repository(pool, None, repo))
    ignore(@db_test.set_bob_role(pool, "member"))
    assert_true(
      set_vis(bob_write, "private").1
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "code": String("forbidden"), .. },
            ..
          },
          ..
        },
        ..
      },
    )
    assert_true(
      set_vis(write, "private").1
      is {
        "result": {
          "isError": False,
          "structuredContent": { "visibility": String("private"), .. },
          ..
        },
        ..
      },
    )
    assert_false(@repository.can_read_repository(pool, None, repo))
  })
}
