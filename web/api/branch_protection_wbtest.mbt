///|
async test "branch protection API enforces scopes and applies complete policies" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let member_token = @identity.create_access_token(
      pool, bob, "member", "write", 1,
    )
    let endpoint = "/repos/alice/demo/branch-protection"
    let branch = "release/stable"
    let target = endpoint + "?branch=release%2Fstable"
    let rule : Json = {
      "required_approvals": "1",
      "allow_self_approval": true,
      "required_checks": [".github/workflows/ci.yml::job::Test"],
    }
    assert_eq(api_test_request(port, endpoint, "", None).0, 401)
    assert_eq(api_test_request(port, endpoint, member_token, None).0, 404)
    pool.with_client(client => {
      ignore(
        client.execute(
          "INSERT INTO team_member(team_id, user_id, role) VALUES (1, 2, 'member')",
        ),
      )
    })
    assert_eq(api_test_request(port, endpoint, member_token, None).0, 403)
    assert_eq(api_test_request(port, target, member_token, Some(rule)).0, 403)
    assert_eq(
      api_test_request(port, target, member_token, None, verb=Delete).0,
      403,
    )
    assert_eq(api_test_request(port, target, read, Some(rule)).0, 403)
    assert_eq(api_test_request(port, target, read, None, verb=Delete).0, 403)
    let (status, empty) = api_test_request(port, endpoint, read, None)
    assert_eq(status, 200)
    assert_true(empty is { "items": [], .. })

    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    let base = @gitops.branch_sha(dir, "master")
    ignore(@gitops.run_git(dir, ["branch", branch, base]))
    let source = @test_support.merge_test_commit(dir, "feature", base, "Source")
    let mr = @collaboration.create_merge_request(
      pool, scope, dir, alice, "Protected target", "", "feature", branch, false,
    )
    let (status, created) = api_test_request(port, target, write, Some(rule))
    assert_eq(status, 200)
    assert_true(
      created is { "branch": String("release/stable"), "protected": True, .. },
    )
    let (status, listed) = api_test_request(port, endpoint, read, None)
    assert_eq(status, 200)
    assert_true(
      listed
      is {
        "items": [
          {
            "branch": String("release/stable"),
            "required_approvals": String("1"),
            "allow_self_approval": True,
            "required_checks": [String(".github/workflows/ci.yml::job::Test")],
            ..
          },
        ],
        ..
      },
    )
    let update = "\{base} \{source} refs/heads/\{branch}"
    try @collaboration.check_received_ref_rules(pool, scope, update) catch {
      @domain.Forbidden(..) => ()
      err => raise err
    } noraise {
      _ => fail("protected branch accepted a direct update")
    }
    let generation = @collaboration.require_merge_request(
        pool,
        scope,
        mr.number,
      ).check_generation
    assert_true(generation > mr.check_generation)

    assert_eq(
      api_test_request(
        port,
        target,
        write,
        Some({ "required_approvals": "0", "allow_self_approval": false }),
      ).0,
      400,
    )
    assert_eq(
      api_test_request(
        port,
        endpoint + "?branch=release%00stable",
        write,
        Some(rule),
      ).0,
      400,
    )
    assert_eq(api_test_request(port, endpoint, read, None).1, listed)
    let replacement : Json = {
      "required_approvals": "0",
      "allow_self_approval": false,
      "required_checks": [".github/workflows/other.yml"],
    }
    assert_eq(api_test_request(port, target, write, Some(replacement)).0, 200)
    let (_, replaced) = api_test_request(port, endpoint, read, None)
    assert_true(
      replaced
      is {
        "items": [
          {
            "required_approvals": String("0"),
            "allow_self_approval": False,
            "required_checks": [String(".github/workflows/other.yml")],
            ..
          },
        ],
        ..
      },
    )
    let (status, removed) = api_test_request(
      port,
      target,
      write,
      None,
      verb=Delete,
    )
    assert_eq(status, 200)
    assert_true(
      removed is { "branch": String("release/stable"), "protected": False, .. },
    )
    assert_eq(api_test_request(port, endpoint, read, None).1, empty)
    @collaboration.check_received_ref_rules(pool, scope, update)
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).check_generation,
      generation + 2L,
    )
    pool.with_client(client => {
      let audit = client.query_all(
        "SELECT actor_id,kind FROM repository_audit WHERE repository_id=? AND kind IN ('branch_protected','branch_unprotected') ORDER BY id",
        params=[scope.id],
      )
      assert_eq(
        audit.map(row => (row.get_name("actor_id"), row.get_name("kind"))),
        [
          (alice.id, "branch_protected"),
          (alice.id, "branch_protected"),
          (alice.id, "branch_unprotected"),
        ],
      )
    })
  })
}
