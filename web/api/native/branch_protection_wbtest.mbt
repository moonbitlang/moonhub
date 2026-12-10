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
    assert_eq(
      @web_testkit.api_request(port, endpoint, "", None, prefix="/-/api/v1").0,
      401,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        endpoint,
        member_token,
        None,
        prefix="/-/api/v1",
      ).0,
      404,
    )
    pool.with_client(client => {
      ignore(
        client.execute(
          "INSERT INTO team_member(team_id, user_id, role) VALUES (1, 2, 'member')",
        ),
      )
    })
    assert_eq(
      @web_testkit.api_request(
        port,
        endpoint,
        member_token,
        None,
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        target,
        member_token,
        Some(rule),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        target,
        member_token,
        None,
        verb=Delete,
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        target,
        read,
        Some(rule),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        target,
        read,
        None,
        verb=Delete,
        prefix="/-/api/v1",
      ).0,
      403,
    )
    let (status, empty) = @web_testkit.api_request(
      port,
      endpoint,
      read,
      None,
      prefix="/-/api/v1",
    )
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
    let (status, created) = @web_testkit.api_request(
      port,
      target,
      write,
      Some(rule),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      created is { "branch": String("release/stable"), "protected": True, .. },
    )
    let (status, listed) = @web_testkit.api_request(
      port,
      endpoint,
      read,
      None,
      prefix="/-/api/v1",
    )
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
      @web_testkit.api_request(
        port,
        target,
        write,
        Some({ "required_approvals": "0", "allow_self_approval": false }),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        endpoint + "?branch=release%00stable",
        write,
        Some(rule),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    assert_eq(
      @web_testkit.api_request(port, endpoint, read, None, prefix="/-/api/v1").1,
      listed,
    )
    let replacement : Json = {
      "required_approvals": "0",
      "allow_self_approval": false,
      "required_checks": [".github/workflows/other.yml"],
    }
    assert_eq(
      @web_testkit.api_request(
        port,
        target,
        write,
        Some(replacement),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        target + "&branch=master",
        write,
        None,
        verb=Delete,
        prefix="/-/api/v1",
      ).0,
      400,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        endpoint + "?branch=release%FFstable",
        write,
        Some(rule),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    let (_, replaced) = @web_testkit.api_request(
      port,
      endpoint,
      read,
      None,
      prefix="/-/api/v1",
    )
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
    let (status, removed) = @web_testkit.api_request(
      port,
      target,
      write,
      None,
      verb=Delete,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      removed is { "branch": String("release/stable"), "protected": False, .. },
    )
    assert_eq(
      @web_testkit.api_request(port, endpoint, read, None, prefix="/-/api/v1").1,
      empty,
    )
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

///|
async test "branch protection checks token revocation at the policy write" {
  @web_testkit.with_repository_test_app((port, pool, _, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(pool, alice, "writer", "write", 1)
    let token_id = @identity.access_tokens(pool, alice)[0].id
    let endpoint = "/repos/alice/demo/branch-protection"
    let policy : Json = {
      "required_approvals": "1",
      "allow_self_approval": false,
      "required_checks": [],
    }
    let authenticated = @async.Semaphore(1, initial_value=0)
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        // Observe the initial authentication before releasing the final body byte.
        // This also works when the database suspends the request before reading.
        while @identity.access_tokens(pool, alice)[0].last_used_at is None {
          @async.sleep(10)
        }
        authenticated.release()
      })
      let (response, _) = @web_testkit.partial_body_request(
        port,
        "/-/api/v1" + endpoint + "?branch=master",
        policy.stringify(),
        {
          "Content-Type": "application/json",
          "Authorization": "Bearer " + token,
        },
        authenticated,
        () => @identity.revoke_access_token(pool, alice, token_id),
      )
      assert_eq(response.code, 401)
    })
    let read = @identity.create_access_token(pool, alice, "reader", "read", 1)
    let (_, rules) = @web_testkit.api_request(
      port,
      endpoint,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(rules is { "items": [], .. })
  })
}
