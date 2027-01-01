///|
async test "MCP org and collaborator tools enforce scopes, RBAC, and typed responses" {
  @repo_test.with_repository_test_app(mcp_test_module, (port, pool, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let alice_read = @identity.create_access_token(
      pool, alice, "mcp-org-r", "read", 1,
    )
    let alice_write = @identity.create_access_token(
      pool, alice, "mcp-org-w", "write", 1,
    )
    let bob_read = @identity.create_access_token(
      pool, bob, "mcp-bob-r", "read", 1,
    )
    let bob_write = @identity.create_access_token(
      pool, bob, "mcp-bob-w", "write", 1,
    )
    // Read token cannot call write org tool (HTTP 403)
    assert_eq(
      mcp_tool(port, alice_read, "moonhub_create_org", {
        "org": Json("acme-mcp"),
        "display_name": Json("Acme MCP"),
      }).0,
      403,
    )
    // Create, list, get, and rename organization
    let (create_status, created) = mcp_tool(
      port,
      alice_write,
      "moonhub_create_org",
      { "org": Json("acme-mcp"), "display_name": Json("Acme MCP") },
    )
    assert_eq(create_status, 200)
    assert_true(
      created
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "name_key": String("acme-mcp"),
            "display_name": String("Acme MCP"),
            "role": String("owner"),
            ..
          },
          ..
        },
        ..
      },
      msg=created.stringify(),
    )
    let (_, orgs) = mcp_tool(port, alice_read, "moonhub_list_orgs", {})
    assert_true(orgs.stringify().contains("\"acme-mcp\""))
    // Non-member bob cannot read org
    let (_, bob_denied) = mcp_tool(port, bob_read, "moonhub_get_org", {
      "org": Json("acme-mcp"),
    })
    assert_true(bob_denied is { "result": { "isError": True, .. }, .. })
    // Rename org
    let (_, renamed) = mcp_tool(port, alice_write, "moonhub_rename_org", {
      "org": Json("acme-mcp"),
      "display_name": Json("Acme MCP Labs"),
    })
    assert_true(
      renamed
      is {
        "result": {
          "isError": False,
          "structuredContent": { "display_name": String("Acme MCP Labs"), .. },
          ..
        },
        ..
      },
      msg=renamed.stringify(),
    )
    // Add bob, list members, promote to admin, remove bob
    let team = @identity.get_team_by_name_key(pool, "acme-mcp").unwrap()
    @db_test.add_team_member(pool, team.id, bob.id.0, "member")
    let (_, members) = mcp_tool(port, bob_read, "moonhub_list_org_members", {
      "org": Json("acme-mcp"),
    })
    assert_true(members.stringify().contains("\"bob\""))
    let (_, promoted) = mcp_tool(
      port,
      alice_write,
      "moonhub_set_org_member_role",
      {
        "org": Json("acme-mcp"),
        "username": Json("bob"),
        "role": Json("admin"),
      },
    )
    assert_true(
      promoted
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "name_key": String("bob"),
            "role": String("admin"),
            ..
          },
          ..
        },
        ..
      },
      msg=promoted.stringify(),
    )
    let (_, removed) = mcp_tool(
      port,
      alice_write,
      "moonhub_remove_org_member",
      { "org": Json("acme-mcp"), "username": Json("bob") },
    )
    assert_true(
      removed
      is {
        "result": {
          "isError": False,
          "structuredContent": { "ok": True, .. },
          ..
        },
        ..
      },
      msg=removed.stringify(),
    )
    // Repository collaborator MCP tools: set, list, maintain access, remove
    let (_, collab_saved) = mcp_tool(
      port,
      alice_write,
      "moonhub_set_collaborator",
      {
        "repository": Json("alice/demo"),
        "username": Json("bob"),
        "role": Json("maintain"),
      },
    )
    assert_true(
      collab_saved
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "username": String("bob"),
            "role": String("maintain"),
            ..
          },
          ..
        },
        ..
      },
      msg=collab_saved.stringify(),
    )
    // Maintainer bob can list collaborators via MCP
    let (_, collab_list) = mcp_tool(
      port,
      bob_read,
      "moonhub_list_collaborators",
      { "repository": Json("alice/demo") },
    )
    assert_true(collab_list.stringify().contains("\"bob\""))
    // Bob cannot demote himself? Wait: maintainer bob can manage collaborators, remove himself or alice removes bob
    let (_, collab_removed) = mcp_tool(
      port,
      bob_write,
      "moonhub_remove_collaborator",
      { "repository": Json("alice/demo"), "username": Json("bob") },
    )
    assert_true(
      collab_removed
      is {
        "result": {
          "isError": False,
          "structuredContent": { "ok": True, .. },
          ..
        },
        ..
      },
      msg=collab_removed.stringify(),
    )
  })
}
