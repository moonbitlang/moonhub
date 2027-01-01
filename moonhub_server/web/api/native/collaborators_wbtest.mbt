///|
async test "single-repository collaborators enforce read, write, maintain isolation without exposing sibling private repos" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let demo : @domain.RepoId = { owner: "alice", name: "demo", }
    let sibling : @domain.RepoId = { owner: "alice", name: "sibling-private", }
    @repository.create_managed_repository(pool, root, sibling, "private", false)

    let alice_tok = @identity.create_access_token(
      pool, alice, "collab-alice", "read,write", 1,
    )
    let bob_tok = @identity.create_access_token(
      pool, bob, "collab-bob", "read,write", 1,
    )

    // Before adding Bob: Bob cannot see alice/demo or alice/sibling-private.
    let (denied_demo, _) = @http_test.api_request(
      port,
      "/repos/alice/demo",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(denied_demo, 404)
    let (denied_sib, _) = @http_test.api_request(
      port,
      "/repos/alice/sibling-private",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(denied_sib, 404)

    // 1. Grant Bob `read` access ONLY to alice/demo.
    let (put_read, put_read_json) = @http_test.api_request(
      port,
      "/repos/alice/demo/collaborators/bob",
      alice_tok,
      Some({ "role": "read" }),
      verb=@http.Put,
      prefix="/-/api/v1",
    )
    assert_eq(put_read, 200, msg=put_read_json.stringify())
    assert_true(put_read_json is { "username": "bob", "role": "read", .. })

    // Bob can read alice/demo, CANNOT write to alice/demo, CANNOT see sibling-private.
    let (ok_demo, _) = @http_test.api_request(
      port,
      "/repos/alice/demo",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(ok_demo, 200)
    assert_true(@repository.can_access_repository(pool, bob, demo, Read))
    assert_false(@repository.can_access_repository(pool, bob, demo, Write))
    assert_false(@repository.can_access_repository(pool, bob, sibling, Read))
    let (still_denied_sib, _) = @http_test.api_request(
      port,
      "/repos/alice/sibling-private",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(still_denied_sib, 404)
    let (list_denied, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/collaborators",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(list_denied, 403)

    // 2. Upgrade Bob to `write` (intern/external contributor on single repo).
    let (put_write, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/collaborators/bob",
      alice_tok,
      Some({ "role": "write" }),
      verb=@http.Put,
      prefix="/-/api/v1",
    )
    assert_eq(put_write, 200)
    assert_true(@repository.can_access_repository(pool, bob, demo, Write))
    assert_false(@repository.can_access_repository(pool, bob, sibling, Read))
    // Write collaborator still cannot manage collaborators or escalate privileges.
    let (write_manage_denied, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/collaborators",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(write_manage_denied, 403)

    // 3. Upgrade Bob to `maintain`: can view/manage collaborators on alice/demo ONLY.
    let (put_maint, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/collaborators/bob",
      alice_tok,
      Some({ "role": "maintain" }),
      verb=@http.Put,
      prefix="/-/api/v1",
    )
    assert_eq(put_maint, 200)
    let (maint_list, maint_json) = @http_test.api_request(
      port,
      "/repos/alice/demo/collaborators",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(maint_list, 200)
    assert_true(
      maint_json
      is { "items": [{ "username": "bob", "role": "maintain", .. }], .. },
    )
    assert_false(@repository.can_access_repository(pool, bob, sibling, Read))

    // 4. Removing Bob immediately revokes all access to alice/demo.
    let (del_code, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/collaborators/bob",
      alice_tok,
      None,
      verb=@http.Delete,
      prefix="/-/api/v1",
    )
    assert_eq(del_code, 200)
    assert_false(@repository.can_access_repository(pool, bob, demo, Read))
    let (revoked_demo, _) = @http_test.api_request(
      port,
      "/repos/alice/demo",
      bob_tok,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(revoked_demo, 404)
  })
}

///|
async test "collaborators work with delegated repository tokens, issue assignees, and are cleared on repository transfer" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    assert_true(@identity.create_team(pool, alice, "dest-org", "Dest Org"))
    let dest_org = @identity.get_team_by_name_key(pool, "dest-org").unwrap()
    let demo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, demo)
    let alice_tok = @identity.create_access_token(
      pool, alice, "collab-alice-2", "read,write", 1,
    )
    let bob_tok = @identity.create_access_token(
      pool, bob, "collab-bob-2", "read,write", 1,
    )
    // 1. Read collaborator: can delegate read token, cannot delegate write token, cannot be assigned issues.
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/collaborators/bob",
        alice_tok,
        Some({ "role": "read" }),
        verb=@http.Put,
        prefix="/-/api/v1",
      ).0,
      200,
    )
    ignore(
      @identity.issue_repository_token(
        pool, bob_tok, demo, "bob-read", "read", 5L,
      ),
    )
    try
      ignore(
        @identity.issue_repository_token(
          pool, bob_tok, demo, "bob-write-denied", "write", 5L,
        ),
      )
    catch {
      @domain.NotFound(_) => ()
      err => raise err
    } noraise {
      _ => fail("read collaborator must not issue write repository token")
    }
    assert_false(
      @collaboration.issue_assignees(pool, scope).any(a => a.name_key == "bob"),
    )
    try
      ignore(
        @collaboration.create_issue(
          pool,
          scope,
          alice,
          "Read collab assignee rejected",
          "",
          Some(bob.id),
        ),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("read collaborator must not be eligible issue assignee")
    }
    // 2. Write collaborator: can delegate write token AND is eligible issue assignee.
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/collaborators/bob",
        alice_tok,
        Some({ "role": "write" }),
        verb=@http.Put,
        prefix="/-/api/v1",
      ).0,
      200,
    )
    ignore(
      @identity.issue_repository_token(
        pool, bob_tok, demo, "bob-write", "write", 5L,
      ),
    )
    assert_true(
      @collaboration.issue_assignees(pool, scope).any(a => a.name_key == "bob"),
    )
    let issue_num = @collaboration.create_issue(
      pool,
      scope,
      alice,
      "Assigned to external write collaborator",
      "",
      Some(bob.id),
    )
    let created = @collaboration.require_issue(pool, scope, issue_num)
    assert_eq(created.assignee_id, Some(bob.id))
    // 3. Upgrade to maintain, then transfer repo to dest-org -> collaborators must be cleared!
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/collaborators/bob",
        alice_tok,
        Some({ "role": "maintain" }),
        verb=@http.Put,
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let transferred = @repository.transfer_repository(
      pool,
      root,
      alice,
      demo,
      scope.id.0,
      dest_org.id,
      "alice/demo",
    )
    assert_eq(transferred.path(), "dest-org/demo")
    assert_false(
      @repository.can_access_repository(pool, bob, transferred, Read),
    )
    let remaining = @repository.list_repository_collaborators(
      pool, alice, transferred,
    )
    assert_true(remaining.is_empty())
  })
}
