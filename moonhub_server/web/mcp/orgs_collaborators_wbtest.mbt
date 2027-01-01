///|
async test "MCP org and collaborator tools enforce scopes, RBAC, and typed responses" {
  @repo_test.with_repository_test_app(mcp_test_module, (port, pool, root, _) => {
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
    // RFC 0009 Phase 2: MCP flat org teams + default_repo_permission end-to-end
    let (_, updated_perm) = mcp_tool(port, alice_write, "moonhub_rename_org", {
      "org": Json("acme-mcp"),
      "default_repo_permission": Json("none"),
    })
    assert_true(
      updated_perm
      is {
        "result": {
          "isError": False,
          "structuredContent": { "default_repo_permission": String("none"), .. },
          ..
        },
        ..
      },
      msg=updated_perm.stringify(),
    )
    @db_test.add_team_member(pool, team.id, bob.id.0, "member")
    let (_, team_created) = mcp_tool(
      port,
      alice_write,
      "moonhub_create_org_team",
      {
        "org": Json("acme-mcp"),
        "slug": Json("runtime"),
        "display_name": Json("Runtime"),
        "description": Json("Runtime engineers"),
      },
    )
    assert_true(
      team_created
      is {
        "result": {
          "isError": False,
          "structuredContent": { "slug": String("runtime"), .. },
          ..
        },
        ..
      },
      msg=team_created.stringify(),
    )
    let (_, team_list) = mcp_tool(port, bob_read, "moonhub_list_org_teams", {
      "org": Json("acme-mcp"),
    })
    assert_true(team_list.stringify().contains("\"runtime\""))
    let (_, team_member_saved) = mcp_tool(
      port,
      alice_write,
      "moonhub_set_org_team_member",
      {
        "org": Json("acme-mcp"),
        "team": Json("runtime"),
        "username": Json("bob"),
        "role": Json("maintainer"),
      },
    )
    assert_true(
      team_member_saved
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "name_key": String("bob"),
            "role": String("maintainer"),
            ..
          },
          ..
        },
        ..
      },
      msg=team_member_saved.stringify(),
    )
    // Create private repo under acme-mcp and verify bob cannot read via MCP until team grant
    let mcp_repo : @domain.RepoId = { owner: "acme-mcp", name: "core", }
    @repository.create_managed_repository(
      pool, root, mcp_repo, "private", false,
    )
    let (_, bob_repo_denied) = mcp_tool(
      port,
      bob_read,
      "moonhub_get_repository",
      { "repository": Json("acme-mcp/core") },
    )
    assert_true(bob_repo_denied is { "result": { "isError": True, .. }, .. })
    // Team maintainer bob CANNOT bind repository via MCP
    let (_, bob_bind_denied) = mcp_tool(
      port,
      bob_write,
      "moonhub_set_org_team_repo",
      {
        "org": Json("acme-mcp"),
        "team": Json("runtime"),
        "repo": Json("core"),
        "role": Json("write"),
      },
    )
    assert_true(bob_bind_denied is { "result": { "isError": True, .. }, .. })
    // Owner alice grants team read access -> bob can now read via MCP
    let (_, repo_granted) = mcp_tool(
      port,
      alice_write,
      "moonhub_set_org_team_repo",
      {
        "org": Json("acme-mcp"),
        "team": Json("runtime"),
        "repo": Json("core"),
        "role": Json("read"),
      },
    )
    assert_true(
      repo_granted
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "name": String("core"),
            "role": String("read"),
            ..
          },
          ..
        },
        ..
      },
      msg=repo_granted.stringify(),
    )
    let (_, bob_repo_ok) = mcp_tool(port, bob_read, "moonhub_get_repository", {
      "repository": Json("acme-mcp/core"),
    })
    assert_true(
      bob_repo_ok is { "result": { "isError": False, .. }, .. },
      msg=bob_repo_ok.stringify(),
    )
    let (_, team_deleted) = mcp_tool(
      port,
      alice_write,
      "moonhub_delete_org_team",
      { "org": Json("acme-mcp"), "team": Json("runtime") },
    )
    assert_true(
      team_deleted
      is {
        "result": {
          "isError": False,
          "structuredContent": { "ok": True, .. },
          ..
        },
        ..
      },
      msg=team_deleted.stringify(),
    )
  })
}
