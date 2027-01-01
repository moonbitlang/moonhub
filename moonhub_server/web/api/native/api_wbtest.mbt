///|
async test "user API token authentication scope repository isolation and version bound writes" {
  @repo_test.with_repository_test_app(native_test_module, (
    port,
    pool,
    root,
    sessions,
  ) => {
    let alice_cookie = sessions.alice
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let bob = @identity.active_user_by_name(pool, "bob")
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let reviewer = @identity.create_access_token(
      pool, admin, "review", "write", 1,
    )
    let outsider = @identity.create_access_token(
      pool, bob, "outside", "read", 1,
    )
    let (status, user_json) = @http_test.api_request(
      port,
      "/user",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      user_json
      is {
        "username": String("alice"),
        "token": {
          "permissions": [String("read")],
          "expires_at": String(exp),
          "repository": Null,
          ..
        },
        ..
      } &&
      !exp.is_empty(),
    )
    let (write_user_status, write_user_json) = @http_test.api_request(
      port,
      "/user",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(write_user_status, 200)
    assert_true(
      write_user_json
      is {
        "token": { "permissions": [String("read"), String("write")], .. },
        ..
      },
    )
    let (outside, outside_error) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      outsider,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(outside, 404)
    assert_true(
      outside_error is { "error": { "code": String("not_found"), .. }, .. },
    )
    let (cookie, _) = @http_test.http_get_path_with_cookie(
      port, "/-/api/v1/user", alice_cookie,
    )
    assert_eq(cookie.code, 401)
    let (denied, denied_error) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues",
      read,
      Some({ "title": "Denied" }),
      prefix="/-/api/v1",
    )
    assert_eq(denied, 403)
    assert_true(
      denied_error is { "error": { "code": String("forbidden"), .. }, .. },
    )
    let (created, json) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues",
      write,
      Some({ "title": "CLI issue" }),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    assert_true(json is { "number": String("1"), .. })
    let (stale_issue, issue_error) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues/1/close",
      write,
      Some({ "edit_version": "2" }),
      prefix="/-/api/v1",
    )
    assert_eq(stale_issue, 400)
    assert_true(
      issue_error is { "error": { "code": String("stale_version"), .. }, .. },
    )
    let git_dir = "\{root}/alice/demo.git"
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "cli",
        @gitops.branch_sha(git_dir, "master"),
        "cli\n",
      ),
    )
    let (created, mr) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      write,
      Some({ "title": "CLI MR", "source": "cli", "target": "master" }),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    let head = @gitops.branch_sha(git_dir, "cli")
    let base = @gitops.branch_sha(git_dir, "master")
    assert_true(
      mr
      is {
        "head": { "sha": String(h), .. },
        "base": { "sha": String(b), .. },
        ..
      } &&
      h == head &&
      b == base,
    )
    for
      legacy in (
        [
          { "version": "1", "decision": "approved" },
          {
            "version": "1",
            "commit_id": head,
            "merge_base_sha": base,
            "check_generation": "1",
            "target": "master",
            "decision": "approved",
          },
        ] : Array[Json]) {
      let (status, rejected) = @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/review",
        reviewer,
        Some(legacy),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
      assert_true(
        rejected is { "error": { "message": String(message), .. }, .. } &&
        message.contains("Upgrade your client"),
      )
    }
    let (approved, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/review",
      reviewer,
      Some({
        "commit_id": head,
        "merge_base_sha": base,
        "check_generation": "1",
        "target": "master",
        "decision": "approved",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(approved, 200)
    let (stale, error) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/review",
      reviewer,
      Some({
        "commit_id": base,
        "merge_base_sha": base,
        "check_generation": "1",
        "target": "master",
        "decision": "approved",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(stale, 409)
    assert_true(error is { "error": { "code": String("stale_head"), .. }, .. })
    let (execute_denied, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/approve-checks",
      write,
      Some({ "version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(execute_denied, 403)
    let (merge_denied, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/merge",
      write,
      Some({ "version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(merge_denied, 403)
    let (unknown_field, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues",
      write,
      Some({ "title": "Bad", "admin": "true" }),
      prefix="/-/api/v1",
    )
    assert_eq(unknown_field, 400)
    let (inbox, _) = @http_test.api_request(
      port,
      "/inbox",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(inbox, 200)
    @identity.revoke_access_token(
      pool,
      alice,
      @identity.access_tokens(pool, alice)[0].id,
    )
    let (revoked, revoked_error) = @http_test.api_request(
      port,
      "/user",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(revoked, 401)
    assert_true(
      revoked_error is { "error": { "code": String("unauthorized"), .. }, .. },
    )
  })
}

///|
async test "write tokens cannot implicitly approve MR execution and cancelled runs stay authorized" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, alice, "write", "write", 1)
    let execute = @identity.create_access_token(
      pool, alice, "execute", "execute", 1,
    )
    let merge = @identity.create_access_token(pool, alice, "merge", "merge", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, alice, repo)
    let git_dir = repo.git_dir(root)
    let workflow = "name: test\non: workflow_dispatch\njobs:\n  check:\n    runs-on: [self-hosted, linux]\n    steps:\n      - run: echo test\n"
    let base = @test_support.workflow_commit(
      git_dir,
      workflow,
      include_verify=true,
    )
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/master", base]),
    )
    ignore(
      @test_support.merge_test_commit(
        git_dir,
        "api",
        base,
        "api\n",
        preserve_files=true,
      ),
    )
    @collaboration.save_branch_rule(
      pool,
      scope,
      git_dir,
      alice,
      "master",
      Protect({
        approvals: 0L,
        checks: [
          @collaboration.parse_required_check(".github/workflows/build.yml"),
          @collaboration.parse_required_check(".github/workflows/verify.yml"),
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
    )
    let (created, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs",
      write,
      Some({
        "title": "No implicit execution",
        "source": "api",
        "target": "master",
      }),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    let mr = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].state,
      "awaiting_approval",
    )
    let checks_path = "/repos/alice/demo/mrs/1/checks"
    let read = @identity.create_access_token(pool, alice, "reader", "read", 1)
    // Scheduling must not block an independent checks read.
    let (status, checks) = pool.with_transaction(tx => {
      tx.lock(Schedule(1L))
      @async.with_timeout(5000, () => {
        @http_test.api_request(
          port,
          checks_path,
          read,
          None,
          prefix="/-/api/v1",
        )
      })
    })
    assert_eq(status, 200)
    assert_true(
      checks
      is {
        "head": { "sha": String(_), .. },
        "checks": Array([{ "status": String("awaiting_approval"), .. }, ..]),
        "merge_readiness": {
          "status": String("blocked"),
          "code": String("checks_approval_required"),
          ..
        },
        ..
      },
    )
    let (gated, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/merge",
      merge,
      Some({
        "sha": mr.head_sha.unwrap(),
        "target": mr.target,
        "merge_base_sha": mr.merge_base_sha.unwrap(),
        "check_generation": mr.check_generation.to_string(),
        "edit_version": mr.edit_version.to_string(),
      }),
      prefix="/-/api/v1",
    )
    assert_eq(gated, 400)
    let (status, rejected) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/approve-checks",
      execute,
      Some({
        "sha": mr.head_sha.unwrap(),
        "target": mr.target,
        "check_generation": (mr.check_generation + 1L).to_string(),
      }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 409)
    assert_true(
      rejected is { "error": { "code": String("stale_authorization"), .. }, .. },
    )
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].state,
      "awaiting_approval",
    )
    let (approved, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/approve-checks",
      execute,
      Some({
        "sha": mr.head_sha.unwrap(),
        "target": mr.target,
        "check_generation": mr.check_generation.to_string(),
      }),
      prefix="/-/api/v1",
    )
    assert_eq(approved, 200)
    let (_, checks) = @http_test.api_request(
      port,
      checks_path,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      checks
      is {
        "merge_readiness": {
          "status": String("waiting"),
          "code": String("checks_pending"),
          ..
        },
        ..
      },
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    assert_eq(
      @db_test.fail_workflow_check(pool, mr.id, ".github/workflows/verify.yml"),
      1,
    )
    let (_, checks) = @http_test.api_request(
      port,
      checks_path,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      checks
      is {
        "merge_readiness": {
          "status": String("blocked"),
          "code": String("checks_failed"),
          ..
        },
        ..
      },
    )
    assert_eq(@db_test.succeed_workflow_checks(pool, mr.id), 2)
    let (_, checks) = @http_test.api_request(
      port,
      checks_path,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      checks is { "merge_readiness": { "status": String("ready"), .. }, .. },
    )
    let prior = @gitops.branch_sha(git_dir, "api")
    let advanced = @test_support.merge_test_commit(
      git_dir, "api", base, "moved source\n",
    )
    let key = @identity.random_hex(16)
    let updates = "\{prior} \{advanced} refs/heads/api\n"
    @repository.record_received_transaction(
      pool,
      alice,
      scope.repo,
      key,
      "prepared",
      updates,
    )
    @repository.record_received_transaction(
      pool,
      alice,
      scope.repo,
      key,
      "committed",
      updates,
    )
    let (_, checks) = @http_test.api_request(
      port,
      checks_path,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      checks
      is {
        "head": { "sha": String(_), .. },
        "merge_readiness": {
          "status": String("waiting"),
          "code": String("comparison_pending"),
          ..
        },
        ..
      },
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, 1L).head_sha,
      Some(prior),
    )

    let tree = @gitops.merge_git(git_dir, ["rev-parse", "master^{tree}"])
      .trim()
      .to_owned()
    let orphan = @gitops.merge_git(git_dir, [
        "commit-tree", tree, "-m", "unrelated",
      ])
      .trim()
      .to_owned()
    ignore(@gitops.merge_git(git_dir, ["update-ref", "refs/heads/api", orphan]))
    let key = @identity.random_hex(16)
    let updates = "\{advanced} \{orphan} refs/heads/api\n"
    @repository.record_received_transaction(
      pool,
      alice,
      scope.repo,
      key,
      "prepared",
      updates,
    )
    @repository.record_received_transaction(
      pool,
      alice,
      scope.repo,
      key,
      "committed",
      updates,
    )
    assert_true(
      @collaboration.refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
      ),
    )
    let (_, checks) = @http_test.api_request(
      port,
      checks_path,
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      checks
      is {
        "head": { "sha": String(_), .. },
        "merge_readiness": {
          "status": String("blocked"),
          "code": String("comparison_unavailable"),
          ..
        },
        ..
      },
    )

    let (created, run) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs",
      execute,
      Some({ "branch": "master", "workflow": ".github/workflows/build.yml" }),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    guard run is { "number": String(number), .. } else { fail("run missing") }
    assert_true(
      run
      is {
        "context": {
          "repository": String("alice/demo"),
          "event_name": String("workflow_dispatch"),
          "head_ref": String(""),
          "base_ref": String(""),
          ..
        },
        ..
      },
    )
    let (_, detail) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs/" + number,
      execute,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      detail
      is {
        "run": {
          "context": { "event_name": String("workflow_dispatch"), .. },
          ..
        },
        ..
      },
    )
    let (cancelled, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs/\{number}/cancel",
      execute,
      Some({}),
      prefix="/-/api/v1",
    )
    assert_eq(cancelled, 200)
    let (rerun, again) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs/\{number}/rerun",
      execute,
      Some({ "failed_only": true }),
      prefix="/-/api/v1",
    )
    assert_eq(rerun, 200)
    guard run is { "run_id": String(public_id), .. } else {
      fail("public run ID missing")
    }
    assert_true(
      again is { "run_id": String(id), "run_attempt": "2", .. } &&
      id == public_id,
    )
    let (_, history) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs/" + number,
      execute,
      None,
      prefix="/-/api/v1",
    )
    assert_true(
      history is { "attempts": Array(attempts), .. } && attempts.length() == 2,
    )
    let (invalid, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs/" + number + "/rerun",
      execute,
      Some({ "failed_only": "true" }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
  })
}

///|
async test "optional pull request discovery cannot turn API write permission into execution authority" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, actor, "writer", "write", 1)
    let execute = @identity.create_access_token(
      pool, actor, "executor", "execute", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(
      dir,
      @test_support.single_job_workflow.replace_all(
        old="workflow_dispatch",
        new="pull_request",
      ),
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    ignore(
      @test_support.merge_test_commit(
        dir,
        "api",
        base,
        "optional\n",
        preserve_files=true,
      ),
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/mrs",
        write,
        Some({ "title": "Optional CI", "source": "api", "target": "master" }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let mr = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(
      @collaboration.merge_checks(pool, mr)[0].state,
      "awaiting_approval",
    )
    assert_true(@runtime.list_runs(pool, actor, repo).is_empty())
    let (status, json) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/checks",
      write,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_true(
      json
      is {
        "checks": Array(
          [{ "required": False, "status": String("awaiting_approval"), .. }],
        ),
        ..
      },
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/approve-checks",
        write,
        Some({ "version": "1" }),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/approve-checks",
        execute,
        Some({
          "sha": mr.head_sha.unwrap(),
          "target": mr.target,
          "check_generation": mr.check_generation.to_string(),
        }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    ignore(@db_test.poll_all_checks(pool))
    assert_true(@pipeline.run_next_merge_check(pool, root))
    assert_eq(@runtime.list_runs(pool, actor, repo).length(), 1)
  })
}

///|
async test "API reopen observes closed source updates before a later push synchronizes" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, actor, "writer", "write", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let workflow = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on: {pull_request: {types: [synchronize]}}",
    )
    let base = @test_support.workflow_commit(dir, workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let source = @test_support.merge_test_commit(
      dir,
      "api",
      base,
      "initial\n",
      preserve_files=true,
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/mrs",
        write,
        Some({
          "title": "Reopen then synchronize",
          "source": "api",
          "target": "master",
        }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/close",
        write,
        Some({ "edit_version": "1" }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let closed_source = @test_support.merge_test_commit(
      dir,
      "api",
      source,
      "changed while closed\n",
      preserve_files=true,
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "-d", "refs/heads/api"]))
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/reopen",
        write,
        Some({ "edit_version": "2" }),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    let closed = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(closed.status, "closed")
    assert_eq(closed.edit_version.0, 2L)
    assert_eq(closed.head_sha, Some(source))
    ignore(
      @gitops.merge_git(dir, ["update-ref", "refs/heads/api", closed_source]),
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/mrs/1/reopen",
        write,
        Some({ "edit_version": "2" }),
        prefix="/-/api/v1",
      ).0,
      200,
    )
    let reopened = @collaboration.require_merge_request(pool, scope, 1L)
    assert_eq(reopened.head_sha, Some(closed_source))
    let activity = @collaboration.list_merge_activity(pool, reopened, 1L)
    assert_eq(activity[0].kind, "reopen")
    assert_eq(activity[0].version, reopened.range_activity_id)
    assert_true(reopened.range_activity_id != closed.range_activity_id)
    assert_eq(
      @collaboration.current_comparison(reopened).source_sha,
      closed_source,
    )
    {
      let row = @db_test.workflow_event_status(pool, reopened.id)
      assert_eq((row.workflow_event : String), "reopened")
      assert_false((row.workflow_event_pending : Bool))
      assert_true(@db_test.execution_approval_count(pool) == 0)
    }
    // No worker poll has occurred between the reopen request and this push.
    let next = @test_support.merge_test_commit(
      dir,
      "api",
      closed_source,
      "changed after reopening\n",
      preserve_files=true,
    )
    let key = @identity.random_hex(16)
    let updates = "\{closed_source} \{next} refs/heads/api\n"
    for phase in ["prepared", "committed"] {
      @repository.record_received_transaction(
        pool,
        actor,
        repo,
        key,
        phase,
        updates,
        workflow_events=false,
      )
    }
    assert_true(
      @collaboration.refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
      ),
    )
    assert_true(@pipeline.run_next_merge_check(pool, root))
    let latest = @collaboration.require_merge_request(pool, scope, 1L)
    let event = @db_test.workflow_event_status(pool, reopened.id)
    assert_eq(event.workflow_event, "synchronize")
    assert_false(event.workflow_event_pending)
    assert_eq(latest.head_sha, Some(next))
    assert_eq(@collaboration.current_comparison(latest).source_sha, next)
    let checks = @collaboration.merge_checks(pool, latest)
    assert_eq(checks.length(), 1)
    assert_eq(checks[0].state, "awaiting_approval")
    assert_true(@runtime.list_runs(pool, actor, repo).is_empty())
  })
}

///|
async test "API Ready binds one workflow and activity to the latest draft comparison" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let write = @identity.create_access_token(pool, actor, "writer", "write", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let dir = repo.git_dir(root)
    let workflow = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on: {pull_request: {types: [ready_for_review]}}",
    )
    let base = @test_support.workflow_commit(dir, workflow)
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let first = @test_support.merge_test_commit(
      dir,
      "api",
      base,
      "draft\n",
      preserve_files=true,
    )
    let draft = @collaboration.create_merge_request(
      pool, scope, dir, actor, "Ready", "", "api", "master", true,
    )
    let head = @test_support.merge_test_commit(
      dir,
      "api",
      first,
      "ready\n",
      preserve_files=true,
    )
    let (status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/mrs/1/ready",
      write,
      Some({ "edit_version": "1" }),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    let ready = @collaboration.require_merge_request(pool, scope, draft.number)
    assert_false(ready.draft)
    assert_eq(ready.head_sha, Some(head))
    assert_eq(@db_test.execution_approval_count(pool), 0)
    assert_true(ready.range_activity_id != draft.range_activity_id)
    let activity = @collaboration.list_merge_activity(pool, ready, 1L)
    assert_eq(activity.map(a => a.kind), ["ready", "updated", "opened"])
    assert_eq(activity[0].version, ready.range_activity_id)
    assert_true(@pipeline.run_next_workflow_event(pool, root))
    assert_false(@pipeline.run_next_workflow_event(pool, root))
    let runs = @runtime.list_runs(pool, actor, repo)
    assert_eq(runs.length(), 1)
    assert_eq(runs[0].commit_sha, head)
    let context = runs[0].context.unwrap()
    assert_eq(context.sha, head)
    let event = context.event.unwrap()
    assert_eq(event["action"], Json::string("ready_for_review"))
    assert_true(
      event.get("pull_request")
      is Some(
        {
          "head": { "sha": String(source), .. },
          "base": { "sha": String(target), .. },
          "draft": False,
          ..
        },
      ) &&
      source == head &&
      target == base,
    )
  })
}

///|
async test "issue list supports compact view and full multi-page escaped payloads within 8 MiB" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, _, _) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, {
      owner: "alice",
      name: "demo",
    })
    let read = @identity.create_access_token(pool, alice, "read", "read", 1)
    let escaped = "\u{001f}".repeat(20000)
    for i in 1..<=51 {
      ignore(
        @collaboration.create_issue(
          pool,
          scope,
          alice,
          "probe \{i}",
          escaped,
          None,
        ),
      )
    }
    let (invalid_status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues?status=open&page=1&view=bogus",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(invalid_status, 400)

    let (compact_status, compact_page1) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues?status=open&page=1&view=compact",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(compact_status, 200)
    assert_true(compact_page1.stringify().length() < 32768)
    guard compact_page1
      is { "items": Array(compact_items), "has_more": True, .. } else {
      fail("expected 50 compact items with has_more=true")
    }
    assert_eq(compact_items.length(), 50)
    assert_true(
      compact_items[0]
      is { "number": String("51"), "title": String("probe 51"), .. },
    )
    assert_true(compact_items[0] is Object(obj) && !obj.contains("description"))

    let (full_status, full_page1) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues?status=open&page=1",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(full_status, 200)
    let full_bytes = @utf8.encode(full_page1.stringify()).length()
    assert_true(full_bytes > 4 * 1024 * 1024 && full_bytes < 8 * 1024 * 1024)
    guard full_page1 is { "items": Array(full_items), "has_more": True, .. } else {
      fail("expected 50 full items with has_more=true")
    }
    assert_eq(full_items.length(), 50)
    assert_true(
      full_items[0]
      is { "number": String("51"), "description": String(desc), .. } &&
      desc == escaped,
    )

    let (page2_status, page2) = @http_test.api_request(
      port,
      "/repos/alice/demo/issues?status=open&page=2&view=compact",
      read,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(page2_status, 200)
    guard page2 is { "items": Array(page2_items), "has_more": False, .. } else {
      fail("expected final compact issue on page 2")
    }
    assert_eq(page2_items.length(), 1)
    assert_true(
      page2_items[0]
      is { "number": String("1"), "title": String("probe 1"), .. },
    )
  })
}
