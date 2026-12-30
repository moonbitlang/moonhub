///|
async test "run API selects original PR workflow jobs with execute permission and leaves source pinned" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let execute = @identity.create_access_token(
      pool, actor, "select-jobs", "execute", 1,
    )
    let write = @identity.create_access_token(
      pool, actor, "no-execution", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let source = @test_support.single_job_workflow
      .replace_all(old="workflow_dispatch", new="pull_request")
      .replace_all(
        old="    runs-on: [self-hosted, linux]",
        new="    runs-on: ${{ matrix.os }}\n    strategy: {matrix: {os: [ubuntu-24.04, macos-15]}}",
      )
    let sha = @test_support.workflow_commit(repo.git_dir(root), source)
    let request : Json = {
      "branch": "pipeline",
      "workflow": ".github/workflows/build.yml",
      "jobs": ["build[1]"],
    }
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/runs",
        write,
        Some(request),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    for
      jobs in [
        Json("build"),
        Json([1]),
        Json(["missing"]),
        Json(["build", "build"]),
        Json(["build", "build[1]"]),
        Json(["build[3]"]),
      ] {
      let (status, _) = @http_test.api_request(
        port,
        "/repos/alice/demo/runs",
        execute,
        Some({
          "branch": "pipeline",
          "workflow": ".github/workflows/build.yml",
          "jobs": jobs,
        }),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
    }
    let (status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs",
      execute,
      Some(request),
      prefix="/-/api/v1",
    )
    assert_eq(status, 200)
    assert_eq(@gitops.branch_sha(repo.git_dir(root), "pipeline"), sha)
    let run = @runtime.get_run(pool, actor, repo, @runtime.RunNumber::new(1L))
    assert_eq(run.workflow_source, source)
    assert_eq(run.definition.jobs.map(job => job.id), ["build[1]"])
    assert_true(run.definition.jobs[0].runs_on.contains("ubuntu-24.04"))
  })
}

///|
async test "run API requires explicit jobs and a repository grant for a manual runner group" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    let execute = @identity.create_access_token(
      pool, actor, "runner-group", "execute", 1,
    )
    let write = @identity.create_access_token(
      pool, actor, "no-execution", "write", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let source = @test_support.single_job_workflow
    let sha = @test_support.workflow_commit(repo.git_dir(root), source)
    let c = @runtime.Coordinator::new(pool)
    c.save_runner_group(admin, "trusted", 0L, [], [])
    let path = "/repos/alice/demo/runs"
    let body : Map[String, Json] = {
      "branch": "pipeline",
      "workflow": ".github/workflows/build.yml",
      "runner_group": "trusted",
    }
    assert_eq(
      @http_test.api_request(
        port,
        path,
        execute,
        Some(Json(body)),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    body["jobs"] = Json(["build"])
    assert_eq(
      @http_test.api_request(
        port,
        path,
        write,
        Some(Json(body)),
        prefix="/-/api/v1",
      ).0,
      403,
    )
    assert_eq(
      @http_test.api_request(
        port,
        path,
        execute,
        Some(Json(body)),
        prefix="/-/api/v1",
      ).0,
      400,
    )
    c.save_runner_group(admin, "trusted", 1L, [], [repo])
    for invalid in [Json::null(), Json(1), Json("")] {
      body["runner_group"] = invalid
      assert_eq(
        @http_test.api_request(
          port,
          path,
          execute,
          Some(Json(body)),
          prefix="/-/api/v1",
        ).0,
        400,
      )
    }
    body["runner_group"] = Json("trusted")
    for (number, prefix) in [(1L, "/-/api/v1")] {
      assert_eq(
        @http_test.api_request(port, path, execute, Some(Json(body)), prefix~).0,
        200,
      )
      let run = @runtime.get_run(
        pool,
        actor,
        repo,
        @runtime.RunNumber::new(number),
      )
      assert_eq(run.commit_sha, sha)
      assert_eq(run.workflow_source, source)
      assert_eq(run.definition.jobs[0].runner_group, "trusted")
    }
  })
}

///|
async test "run API accepts typed dispatch inputs and rejects invalid input objects" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let execute = @identity.create_access_token(
      pool, actor, "dispatch", "execute", 1,
    )
    let write = @identity.create_access_token(pool, actor, "write", "write", 1)
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let workflow = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on:\n  workflow_dispatch:\n    inputs:\n      version: {type: string, required: true}\n      release: {type: boolean, default: false}\n      count: {type: number, default: 1}\n      channel: {type: choice, options: [stable, beta], default: stable}",
    )
    ignore(@test_support.workflow_commit(repo.git_dir(root), workflow))
    let (denied, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs",
      write,
      Some({
        "branch": "pipeline",
        "workflow": ".github/workflows/build.yml",
        "inputs": { "version": "1.2.3" },
      }),
      prefix="/-/api/v1",
    )
    assert_eq(denied, 403)
    for
      jobs in [
        Json::null(),
        Json([false]),
        Json(Array::make(17, Json("build"))),
      ] {
      let (status, _) = @http_test.api_request(
        port,
        "/repos/alice/demo/runs",
        execute,
        Some({
          "branch": "pipeline",
          "workflow": ".github/workflows/build.yml",
          "inputs": { "version": "1.2.3" },
          "jobs": jobs,
        }),
        prefix="/-/api/v1",
      )
      assert_eq(status, 400)
    }
    for
      inputs in [
        ({ "version": "1.2.3", "count": [] } : Json),
        ({ "version": "1.2.3", "count": {} } : Json),
        Json("bad"),
        Json::null(),
        Json({ "unknown": "value" }),
        Json({ "version": "1.2.3", "release": "not-a-boolean" }),
        Json({ "version": "1.2.3", "channel": "nightly" }),
        Json::object(Map([])),
      ] {
      let (invalid, _) = @http_test.api_request(
        port,
        "/repos/alice/demo/runs",
        execute,
        Some({
          "branch": "pipeline",
          "workflow": ".github/workflows/build.yml",
          "inputs": inputs,
        }),
        prefix="/-/api/v1",
      )
      assert_eq(invalid, 400)
    }
    let (created, run) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs",
      execute,
      Some({
        "branch": "pipeline",
        "workflow": ".github/workflows/build.yml",
        "inputs": { "version": "1.2.3", "release": true, "count": 2.5 },
      }),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    assert_true(
      run
      is {
        "number": String("1"),
        "context": {
          "inputs": {
            "version": String("1.2.3"),
            "release": True,
            "count": Number(2.5, ..),
            "channel": String("stable"),
            ..
          },
          ..
        },
        ..
      },
    )
  })
}

///|
async test "run API transports the maximum UTF8 dispatch payload and rejects larger inputs" {
  @repo_test.with_repository_test_app(native_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let token = @identity.create_access_token(
      pool, actor, "dispatch", "execute", 1,
    )
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let workflow = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on:\n  workflow_dispatch:\n    inputs:\n      payload: {required: true}",
    )
    ignore(@test_support.workflow_commit(repo.git_dir(root), workflow))
    let overhead = @utf8.encode(Json({ "payload": "" }).stringify()).length()
    let remaining = 65535 - overhead
    let value = "文".repeat(remaining / 3) + "a".repeat(remaining % 3)
    let inputs : Json = { "payload": value }
    assert_eq(@utf8.encode(inputs.stringify()).length(), 65535)
    let body : Json = {
      "branch": "pipeline",
      "workflow": ".github/workflows/build.yml",
      "inputs": inputs,
    }
    assert_true(@utf8.encode(body.stringify()).length() > 65536)
    let (created, run) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs",
      token,
      Some(body),
      prefix="/-/api/v1",
    )
    assert_eq(created, 200)
    assert_true(
      run is { "context": { "inputs": Object(actual), .. }, .. } &&
      actual.get("payload") == Some(Json(value)),
    )
    let (invalid, error) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs",
      token,
      Some({
        "branch": "pipeline",
        "workflow": ".github/workflows/build.yml",
        "inputs": { "payload": value + "x" },
      }),
      prefix="/-/api/v1",
    )
    assert_eq(invalid, 400)
    assert_true(error.stringify().contains("65535"))
    let (oversized, error) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs",
      token,
      Some({ "branch": "x".repeat(73728), "workflow": "build.yml" }),
      prefix="/-/api/v1",
    )
    assert_eq(oversized, 400)
    assert_true(
      error
      is { "error": { "message": String("request body is too large"), .. }, .. },
    )
    let (unchanged, error) = @http_test.api_request(
      port,
      "/repos/alice/demo/runs/1/rerun",
      token,
      Some({ "padding": "x".repeat(65536) }),
      prefix="/-/api/v1",
    )
    assert_eq(unchanged, 400)
    assert_true(
      error
      is { "error": { "message": String("request body is too large"), .. }, .. },
    )
    assert_eq(@runtime.list_runs(pool, actor, repo).length(), 1)
  })
}
