///|
async test "MCP branch protection tools validate policy and enforce permissions" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let outsider = @identity.create_access_token(pool, bob, "write", "write", 1)
    let set = "moonhub_set_branch_protection"
    let list = "moonhub_list_branch_protection"
    let remove = "moonhub_remove_branch_protection"
    let repo = Json("alice/demo")
    let branch = Json("release/stable")
    let policy : Map[String, Json] = {
      "repository": repo,
      "branch": branch,
      "required_approvals": Json("1"),
      "allow_self_approval": Json::boolean(false),
      "dismiss_stale_approvals": Json::boolean(false),
      "require_last_push_approval": Json::boolean(true),
      "required_checks": [" .github/workflows/ci.yml"],
    }
    assert_eq(mcp_tool(port, read, set, policy).0, 403)
    let (_, invalid) = mcp_tool(port, write, set, policy)
    assert_true(invalid is { "result": { "isError": True, .. }, .. })
    policy["required_checks"] = [
      {
        "kind": "check",
        "workflow": ".github/workflows/ci.yml",
        "name": "build",
      },
    ]
    let (_, denied) = mcp_tool(port, outsider, set, policy)
    assert_true(denied is { "result": { "isError": True, .. }, .. })
    let (_, created) = mcp_tool(port, write, set, policy)
    assert_true(
      created
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "branch": String("release/stable"),
            "protected": True,
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, listed) = mcp_tool(port, read, list, { "repository": repo })
    assert_true(
      listed
      is {
        "result": {
          "structuredContent": {
            "items": [
              {
                "branch": String("release/stable"),
                "dismiss_stale_approvals": False,
                "require_last_push_approval": True,
                "required_checks": [
                  {
                    "kind": String("check"),
                    "workflow": String(".github/workflows/ci.yml"),
                    "name": String("build"),
                    ..
                  },
                ],
                ..
              },
            ],
            ..
          },
          ..
        },
        ..
      },
    )
    let args = { "repository": repo, "branch": branch }
    assert_eq(mcp_tool(port, read, remove, args).0, 403)
    let (_, removed) = mcp_tool(port, write, remove, args)
    assert_true(
      removed
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "branch": String("release/stable"),
            "protected": False,
            ..
          },
          ..
        },
        ..
      },
    )
  })
}
