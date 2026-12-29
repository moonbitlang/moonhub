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
      "required_checks": [
        {
          "kind": "job",
          "workflow": ".github/workflows/ci.yml",
          "name": "Test",
        },
      ],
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
    ignore(@db_test.add_bob_to_alice(pool))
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
            "dismiss_stale_approvals": True,
            "require_last_push_approval": False,
            "required_checks": [
              {
                "kind": String("job"),
                "workflow": String(".github/workflows/ci.yml"),
                "name": String("Test"),
                ..
              },
            ],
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
      "required_checks": [
        { "kind": "workflow", "workflow": ".github/workflows/other.yml" },
      ],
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
            "required_checks": [
              {
                "kind": String("workflow"),
                "workflow": String(".github/workflows/other.yml"),
                ..
              },
            ],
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
    let audit = @db_test.branch_rule_audit(pool, scope.id)
    assert_eq(audit.map(row => (row.actor_id, row.kind)), [
      (alice.id, "branch_protected"),
      (alice.id, "branch_protected"),
      (alice.id, "branch_unprotected"),
    ])
  })
}

///|
async test "branch protection checks token revocation at the policy write" {
  let started = @async.Semaphore(1, initial_value=0)
  @web_testkit.with_repository_test_app(
    (port, pool, _, _, _) => {
      let alice = @identity.active_user_by_name(pool, "alice")
      let token = @identity.create_access_token(
        pool, alice, "writer", "write", 1,
      )
      let token_id = @identity.access_tokens(pool, alice)[0].id
      let endpoint = "/repos/alice/demo/branch-protection"
      let policy : Json = {
        "required_approvals": "1",
        "allow_self_approval": false,
        "required_checks": [],
      }
      assert_eq(
        partial_authenticated_api_request(
          port,
          started,
          token,
          "/-/api/v1" + endpoint + "?branch=master",
          policy.stringify(),
          () => @identity.revoke_access_token(pool, alice, token_id),
        ),
        401,
      )
      let read = @identity.create_access_token(pool, alice, "reader", "read", 1)
      let (_, rules) = @web_testkit.api_request(
        port,
        endpoint,
        read,
        None,
        prefix="/-/api/v1",
      )
      assert_true(rules is { "items": [], .. })
    },
    body_read_started=started,
  )
}

///|
async test "merge queue API preserves rules across older clients and binds removal to the entry" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(
      pool, alice, "queue settings", "write", 1,
    )
    let read = @identity.create_access_token(
      pool, alice, "queue view", "read", 1,
    )
    let merge = @identity.create_access_token(
      pool, alice, "queue merge", "merge", 1,
    )
    let execute = @identity.create_access_token(
      pool, alice, "queue checks", "execute", 1,
    )
    let prefix = "/-/api/v1"
    let endpoint = "/repos/alice/demo/branch-protection?branch=master"
    let fields : Map[String, Json] = {
      "required_approvals": "0",
      "allow_self_approval": false,
      "required_checks": [],
    }
    let rule = fields.copy()
    rule["merge_queue"] = {
      "merge_method": "squash",
      "build_concurrency": 1,
      "maximum_batch": 2,
    }
    assert_eq(
      @web_testkit.api_request(port, endpoint, write, Some(Json(rule)), prefix~).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        endpoint,
        write,
        Some(Json(fields)),
        prefix~,
      ).0,
      200,
    )
    let (_, configuration) = @web_testkit.api_request(
      port,
      "/repos/alice/demo/branch-protection",
      read,
      None,
      prefix~,
    )
    assert_true(
      configuration
      is {
        "items": [
          {
            "merge_queue": {
              "merge_method": String("squash"),
              "maximum_batch": String("2"),
              ..
            },
            ..
          },
        ],
        ..
      },
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let dir = repo.git_dir(root)
    ignore(
      @test_support.merge_test_commit(
        dir,
        "queue-api",
        @gitops.branch_sha(dir, "master"),
        "queue api\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      alice,
      "API queue",
      "",
      "queue-api",
      "master",
      false,
      authorize_checks=false,
    )
    let mr_path = "/repos/alice/demo/mrs/\{mr.number}"
    let body : Json? = Some({
      "sha": mr.head_sha.unwrap(),
      "target": mr.target,
      "merge_base_sha": mr.merge_base_sha.unwrap(),
      "check_generation": mr.check_generation.to_string(),
      "edit_version": mr.edit_version.to_string(),
    })
    assert_eq(
      @web_testkit.api_request(port, mr_path + "/merge", merge, body, prefix~).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        mr_path + "/approve-checks",
        execute,
        Some({
          "sha": mr.head_sha.unwrap(),
          "target": mr.target,
          "check_generation": mr.check_generation.to_string(),
        }),
        prefix~,
      ).0,
      200,
    )
    assert_eq(
      @web_testkit.api_request(
        port,
        mr_path + "/jump-queue",
        merge,
        body,
        prefix~,
      ).0,
      200,
    )
    let queue = "/repos/alice/demo/merge-queue?branch=master"
    let (status, payload) = @web_testkit.api_request(
      port,
      queue,
      read,
      None,
      prefix~,
    )
    assert_eq(status, 200)
    guard payload
      is {
        "items": [{ "id": String(entry), "state": String("queued"), .. }],
        ..
      } else {
      fail("queue API did not return the active entry")
    }
    let body : Json? = Some({ "queue_entry": entry })
    assert_eq(
      @web_testkit.api_request(port, mr_path + "/dequeue", read, body, prefix~).0,
      403,
    )
    assert_eq(
      @web_testkit.api_request(port, mr_path + "/dequeue", write, body, prefix~).0,
      200,
    )
    let (stale, error) = @web_testkit.api_request(
      port,
      mr_path + "/dequeue",
      write,
      body,
      prefix~,
    )
    assert_eq(stale, 400)
    assert_true(
      error is { "error": { "code": String("stale_version"), .. }, .. },
    )
    assert_true(
      @web_testkit.api_request(port, queue, read, None, prefix~).1
      is { "items": [], .. },
    )
  })
}
