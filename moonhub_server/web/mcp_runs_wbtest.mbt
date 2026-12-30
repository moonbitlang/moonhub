///|
async test "MCP CI tools create query cancel rerun and reject out of scope log reads" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let execute = @identity.create_access_token(
      pool, actor, "executor", "execute", 1,
    )
    let outsider = @identity.create_access_token(
      pool,
      @identity.active_user_by_name(pool, "bob"),
      "outsider",
      "read",
      1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let base = @test_support.workflow_commit(
      dir,
      @test_support.single_job_workflow.replace_all(
        old="workflow_dispatch",
        new="pull_request",
      ),
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
    let (_, data) = mcp_tool(port, execute, "moonhub_create_run", {
      "repository": Json("alice/demo"),
      "branch": Json("master"),
      "workflow": Json(".github/workflows/build.yml"),
      "jobs": ["build"],
    })
    guard data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "number": String(number), .. },
          ..
        },
        ..
      } else {
      fail("run missing")
    }
    let (_, watched) = mcp_tool(port, execute, "moonhub_watch_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "timeout": Json("1"),
    })
    assert_true(
      watched
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "status": String("timed_out"),
            "result": {
              "run": { "status": String("queued" | "running"), .. },
              ..
            },
            ..
          },
          ..
        },
        ..
      },
      msg=watched.stringify(),
    )
    let (_, rejected_wait) = mcp_tool(port, execute, "moonhub_watch_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "timeout": Json("26"),
    })
    assert_true(
      rejected_wait
      is {
        "result": {
          "isError": True,
          "structuredContent": {
            "error": { "status": Number(400, ..), .. },
            ..
          },
          ..
        },
        ..
      },
      msg=rejected_wait.stringify(),
    )
    let coordinator = @runtime.Coordinator::new(pool)
    let provider_token = @identity.random_hex(32)
    let attempt_token = @identity.random_hex(32)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "mcp-test-provider",
        provider_token,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let assignment = coordinator
      .claim(provider_token, {
        environments: None,
        version: 1,
        runner_os: None,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token,
      })
      .unwrap()
    let attempt = @runtime.parse_attempt_id(assignment.attempt_id)
    ignore(coordinator.start(attempt, attempt_token, 1))
    ignore(
      coordinator.append_log(attempt, attempt_token, {
        version: 1,
        sequence: "1",
        step_id: "check",
        stream: "stdout",
        text: "MCP log output\n",
      }),
    )
    let (_, logs) = mcp_tool(port, execute, "moonhub_get_run_logs", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "attempt": Json(assignment.attempt_id),
    })
    assert_true(
      logs
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "chunks": [{ "text": String("MCP log output\n"), .. }],
            "has_more": False,
            "complete": False,
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, execute, "moonhub_get_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "run": { "run_id": String(_), "run_attempt": String(_), .. },
            "jobs": [
              {
                "attempt_id": String(_),
                "actual_conclusion": _,
                "reused_from": _,
                ..
              },
              ..,
            ],
            ..
          },
          ..
        },
        ..
      },
    )
    let (status, rest) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs/" + number,
      execute,
      None,
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    guard rest is Object(full) &&
      full.get("run") is Some(Object(identity)) &&
      full.get("jobs") is Some(Array(jobs)) else {
      fail("invalid run detail")
    }
    for key in ["attempts", "deployments"] {
      assert_true(full.contains(key))
      full.remove(key)
    }
    assert_true(identity.contains("context"))
    identity.remove("context")
    for job in jobs {
      guard job is Object(fields) else { fail("invalid job") }
      for key in ["environment", "scheduling_error"] {
        assert_true(fields.contains(key))
        fields.remove(key)
      }
    }
    assert_true(
      data is { "result": { "structuredContent": compact, .. }, .. } &&
      compact == rest,
    )
    let (_, data) = mcp_tool(port, execute, "moonhub_list_runs", {
      "repository": Json("alice/demo"),
    })
    assert_true(
      data
      is {
        "result": {
          "isError": False,
          "structuredContent": { "items": [_, ..], .. },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, outsider, "moonhub_get_run_logs", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "attempt": Json("1"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    let (_, data) = mcp_tool(port, execute, "moonhub_get_run_logs", {
      "repository": Json("alice/demo"),
      "number": Json(number),
      "attempt": Json("999"),
    })
    assert_true(data is { "result": { "isError": True, .. }, .. })
    let (_, data) = mcp_tool(port, execute, "moonhub_cancel_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
    let (_, pending) = mcp_tool(port, execute, "moonhub_rerun_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(pending is { "result": { "isError": True, .. }, .. })
    ignore(
      coordinator.complete(attempt, attempt_token, {
        version: 1,
        conclusion: "cancelled",
        last_log_sequence: "1",
        outputs: Map([]),
      }),
    )
    let (_, completed) = mcp_tool(port, execute, "moonhub_watch_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(
      completed
      is {
        "result": {
          "isError": False,
          "structuredContent": {
            "status": String("completed"),
            "result": { "run": { "conclusion": String("cancelled"), .. }, .. },
            ..
          },
          ..
        },
        ..
      },
    )
    let (_, data) = mcp_tool(port, execute, "moonhub_rerun_run", {
      "repository": Json("alice/demo"),
      "number": Json(number),
    })
    assert_true(data is { "result": { "isError": False, .. }, .. })
  })
}
