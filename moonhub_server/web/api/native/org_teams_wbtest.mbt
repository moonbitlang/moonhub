///|
async test "RFC 0009 Phase 2: flat org teams, default_repo_permission SSOT across entry points, maintainer boundaries, and org secret policy API" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let alice_read = @identity.create_access_token(
      pool, alice, "p2-alice-r", "read", 1,
    )
    let alice_write = @identity.create_access_token(
      pool, alice, "p2-alice-w", "write", 1,
    )
    let bob_read = @identity.create_access_token(
      pool, bob, "p2-bob-r", "read", 1,
    )
    let bob_write = @identity.create_access_token(
      pool, bob, "p2-bob-w", "write", 1,
    )
    // Create a third active user (initially NOT in the org)
    ignore(@db_test.seed_namespace_user(pool, "test"))
    let carol = @identity.active_user_by_name(pool, "moonhub_invited_admin")
    // 1. Create org and private repo, then set default_repo_permission = "none" via PATCH /orgs/:org
    assert_true(@identity.create_team(pool, alice, "acme-p2", "Acme Phase 2"))
    let org = @identity.get_team_by_name_key(pool, "acme-p2").unwrap()
    let secret_repo : @domain.RepoId = {
      owner: "acme-p2",
      name: "secret-repo",
    }
    @repository.create_managed_repository(
      pool, root, secret_repo, "private", false,
    )
    let (patch_status, patched_org) = org_api_call(
      port,
      Patch,
      "/orgs/acme-p2",
      alice_write,
      Some({ "default_repo_permission": "none" }),
    )
    assert_eq(patch_status, 200)
    assert_true(
      patched_org
      is {
        "display_name": String("Acme Phase 2"),
        "default_repo_permission": String("none"),
        ..
      },
      msg=patched_org.stringify(),
    )
    // Add bob as org member
    @db_test.add_team_member(pool, org.id, bob.id.0, "member")
    // 2. Verify bob has ZERO access across all entry points while default_repo_permission = "none"
    assert_false(
      @repository.can_access_repository(pool, bob, secret_repo, Read),
    )
    assert_false(
      @repository.can_access_repository(pool, bob, secret_repo, Write),
    )
    assert_eq(
      org_api_call(port, Get, "/repos/acme-p2/secret-repo", bob_read, None).0,
      404,
    )
    let (org_repos_status, org_repos_json) = org_api_call(
      port,
      Get,
      "/orgs/acme-p2/repos",
      bob_read,
      None,
    )
    assert_eq(org_repos_status, 200)
    assert_false(org_repos_json.stringify().contains("secret-repo"))
    // Delegated token fails for bob
    let (del_none, _) = org_api_call(
      port,
      Post,
      "/repos/acme-p2/secret-repo/access-tokens",
      bob_write,
      Some({ "name": "del-none", "permission": "read", "minutes": "10" }),
    )
    assert_true(del_none == 403 || del_none == 404, msg="status=\{del_none}")
    // Issue assignees and MR reviewers exclude bob
    let alice_scope = @repository.repository_scope(pool, alice, secret_repo)
    let assignees_none = @collaboration.issue_assignees(pool, alice_scope)
    assert_false(assignees_none.iter().any(p => p.name_key == "bob"))
    // 3. Create flat team "compiler", add bob, grant "read" on secret-repo
    let (tc_status, created_team) = org_api_call(
      port,
      Post,
      "/orgs/acme-p2/teams",
      alice_write,
      Some({
        "slug": "compiler",
        "display_name": "Compiler",
        "description": "Compiler engineering",
      }),
    )
    assert_eq(tc_status, 200)
    assert_true(
      created_team
      is { "slug": String("compiler"), "display_name": String("Compiler"), .. },
      msg=created_team.stringify(),
    )
    // Duplicate slug returns 409
    assert_eq(
      org_api_call(
        port,
        Post,
        "/orgs/acme-p2/teams",
        alice_write,
        Some({ "slug": "compiler", "display_name": "Dup" }),
      ).0,
      409,
    )
    // Adding non-org user to team fails (400)
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/teams/compiler/members/moonhub_invited_admin",
        alice_write,
        Some({ "role": "member" }),
      ).0,
      400,
    )
    // Add bob to compiler team as member
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/teams/compiler/members/bob",
        alice_write,
        Some({ "role": "member" }),
      ).0,
      200,
    )
    // Grant compiler "read" on secret-repo
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/teams/compiler/repos/secret-repo",
        alice_write,
        Some({ "role": "read" }),
      ).0,
      200,
    )
    // Verify bob now has Read ONLY (not Write) across entry points
    assert_true(@repository.can_access_repository(pool, bob, secret_repo, Read))
    assert_false(
      @repository.can_access_repository(pool, bob, secret_repo, Write),
    )
    assert_eq(
      org_api_call(port, Get, "/repos/acme-p2/secret-repo", bob_read, None).0,
      200,
    )
    let (_, org_repos_read) = org_api_call(
      port,
      Get,
      "/orgs/acme-p2/repos",
      bob_read,
      None,
    )
    assert_true(org_repos_read.stringify().contains("secret-repo"))
    let (del_read_ok, _) = org_api_call(
      port,
      Post,
      "/repos/acme-p2/secret-repo/access-tokens",
      bob_write,
      Some({ "name": "del-read", "permission": "read", "minutes": "10" }),
    )
    assert_eq(del_read_ok, 200)
    let (del_write_denied, _) = org_api_call(
      port,
      Post,
      "/repos/acme-p2/secret-repo/access-tokens",
      bob_write,
      Some({ "name": "del-write", "permission": "write", "minutes": "10" }),
    )
    assert_true(
      del_write_denied == 403 || del_write_denied == 404,
      msg="status=\{del_write_denied}",
    )
    assert_false(
      @collaboration.issue_assignees(pool, alice_scope)
      .iter()
      .any(p => p.name_key == "bob"),
    )
    // 4. Elevate compiler repo permission to "write": bob gains Write across all entry points
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/teams/compiler/repos/secret-repo",
        alice_write,
        Some({ "role": "write" }),
      ).0,
      200,
    )
    assert_true(
      @repository.can_access_repository(pool, bob, secret_repo, Write),
    )
    let (del_write_ok, _) = org_api_call(
      port,
      Post,
      "/repos/acme-p2/secret-repo/access-tokens",
      bob_write,
      Some({ "name": "del-write-ok", "permission": "write", "minutes": "10" }),
    )
    assert_eq(del_write_ok, 200)
    assert_true(
      @collaboration.issue_assignees(pool, alice_scope)
      .iter()
      .any(p => p.name_key == "bob"),
    )
    // 5. Team maintainer security boundary (RFC 0009 §4.3):
    // Promote bob to team maintainer and add carol to org
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/teams/compiler/members/bob",
        alice_write,
        Some({ "role": "maintainer" }),
      ).0,
      200,
    )
    @db_test.add_team_member(pool, org.id, carol.id.0, "member")
    // Maintainer bob CAN add and remove org member in compiler team
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/teams/compiler/members/moonhub_invited_admin",
        bob_write,
        Some({ "role": "member" }),
      ).0,
      200,
    )
    assert_true(
      @repository.can_access_repository(pool, carol, secret_repo, Write),
    )
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-p2/teams/compiler/members/moonhub_invited_admin",
        bob_write,
        None,
      ).0,
      200,
    )
    assert_false(
      @repository.can_access_repository(pool, carol, secret_repo, Read),
    )
    // Maintainer bob CANNOT bind/elevate/revoke team repos or edit/delete the team (403)
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/teams/compiler/repos/secret-repo",
        bob_write,
        Some({ "role": "maintain" }),
      ).0,
      403,
    )
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-p2/teams/compiler/repos/secret-repo",
        bob_write,
        None,
      ).0,
      403,
    )
    assert_eq(
      org_api_call(
        port,
        Patch,
        "/orgs/acme-p2/teams/compiler",
        bob_write,
        Some({ "display_name": "Hijacked" }),
      ).0,
      403,
    )
    assert_eq(
      org_api_call(
        port,
        Delete,
        "/orgs/acme-p2/teams/compiler",
        bob_write,
        None,
      ).0,
      403,
    )
    // 6. Removing bob from org cascades team_member deletion and revokes repo access
    assert_eq(
      org_api_call(port, Delete, "/orgs/acme-p2/members/bob", alice_write, None).0,
      200,
    )
    let (_, members_after) = org_api_call(
      port,
      Get,
      "/orgs/acme-p2/teams/compiler/members",
      alice_read,
      None,
    )
    assert_false(members_after.stringify().contains("\"bob\""))
    assert_false(
      @repository.can_access_repository(pool, bob, secret_repo, Read),
    )
    // 7. Organization secret policy API (visibility=selected, repositories, branch, workflow_path, value-optional update)
    let (sec_status, sec_json) = org_api_call(
      port,
      Put,
      "/orgs/acme-p2/secrets/RELEASE_KEY",
      alice_write,
      Some({
        "value": "top-secret-val",
        "visibility": "selected",
        "repositories": ["secret-repo"],
        "branch": "main",
        "workflow_path": ".github/workflows/release.yml",
      }),
    )
    assert_eq(sec_status, 200)
    assert_false(sec_json.stringify().contains("top-secret-val"))
    guard sec_json
      is {
        "visibility": String("selected"),
        "branch": String("main"),
        "workflow_path": String(".github/workflows/release.yml"),
        "version": String(ver),
        ..
      } else {
      fail("unexpected secret metadata: " + sec_json.stringify())
    }
    assert_true(sec_json.stringify().contains("\"secret-repo\""))
    // Metadata-only update without rotating secret value
    let (sec_upd_status, sec_upd_json) = org_api_call(
      port,
      Put,
      "/orgs/acme-p2/secrets/RELEASE_KEY",
      alice_write,
      Some({ "version": ver, "visibility": "all", "branch": "release" }),
    )
    assert_eq(sec_upd_status, 200)
    assert_true(
      sec_upd_json
      is { "visibility": String("all"), "branch": String("release"), .. },
      msg=sec_upd_json.stringify(),
    )
    // Invalid: visibility=all with non-empty repositories returns 400
    assert_eq(
      org_api_call(
        port,
        Put,
        "/orgs/acme-p2/secrets/BAD_SECRET",
        alice_write,
        Some({
          "value": "x",
          "visibility": "all",
          "repositories": ["secret-repo"],
        }),
      ).0,
      400,
    )
  })
}
