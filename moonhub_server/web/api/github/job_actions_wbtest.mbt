///|
async test "job PR metadata and owned check writes enforce scopes commit identity lifetime on the compatibility surface" {
  @repo_test.with_repository_test_app(github_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let scope = @repository.repository_scope(pool, actor, repo)
    let sha = @test_support.workflow_commit(
      repo.git_dir(root),
      @test_support.single_job_workflow +
      "\npermissions: {pull-requests: write, checks: write, actions: read}",
    )
    ignore(
      @test_support.merge_test_commit(
        repo.git_dir(root),
        "automation",
        @gitops.branch_sha(repo.git_dir(root), "master"),
        "automation change\n",
      ),
    )
    let mr = @collaboration.create_merge_request(
      pool,
      scope,
      repo.git_dir(root),
      actor,
      "Automation PR",
      "original",
      "automation",
      "master",
      false,
    )
    let c = @runtime.Coordinator::new(pool)
    ignore(
      c.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "job-api",
        "a".repeat(64),
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let mut first_check = 0L
    let mut first_token = ""
    for i in 0..<3 {
      if i == 2 {
        ignore(
          @test_support.workflow_commit(
            repo.git_dir(root),
            @test_support.single_job_workflow + "\npermissions: {actions: read}",
          ),
        )
      }
      ignore(
        @pipeline.create_run(
          pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
        ),
      )
      let lease = ("b" + i.to_string()).repeat(32)
      let a = c
        .claim("a".repeat(64), {
          version: 1,
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: ("c" + i.to_string()).repeat(16),
          attempt_token: lease,
          runner_os: None,
          environments: None,
        })
        .unwrap()
      let id = @runtime.parse_attempt_id(a.attempt_id)
      ignore(c.start(id, lease, 1, execution_id="d".repeat(32)))
      let token = c.api_runtime(id, lease, {
          version: 1,
          execution_id: "d".repeat(32),
        }).token
      if i < 2 {
        assert_eq(a.version, 20)
      }
      for prefix in ["/api/v3"] {
        let (status, _) = @http_test.api_request(
          port,
          "/repos/alice/demo/pulls/" + mr.number.to_string(),
          token,
          Some({ "title": "Updated via job", "body": "automation metadata" }),
          verb=Patch,
          prefix~,
        )
        assert_eq(status, if i == 2 { 403 } else { 200 })
        let fields : Json = {
          "name": "coverage",
          "head_sha": sha,
          "status": "in_progress",
          "output": { "title": "Coverage", "summary": "## report " + token },
        }
        let (status, created) = @http_test.api_request(
          port,
          "/repos/alice/demo/check-runs",
          token,
          Some(fields),
          prefix~,
        )
        assert_eq(
          status,
          if i == 2 {
            403
          } else {
            201
          },
          msg=created.stringify(),
        )
        if i < 2 {
          guard created is { "id": Number(check_id, ..), .. } else {
            fail("missing check")
          }
          let check_id = check_id.to_int64()
          assert_false(created.stringify().contains(token))
          let route = "/repos/alice/demo/check-runs/" + check_id.to_string()
          let (status, unchanged) = @http_test.api_request(
            port,
            route,
            token,
            Some({}),
            verb=Patch,
            prefix~,
          )
          assert_eq(status, 200)
          assert_true(
            unchanged
            is {
              "name": "coverage",
              "status": "in_progress",
              "conclusion": Null,
              "output": { "title": "Coverage", "summary": String(summary), .. },
              ..
            } &&
            !summary.contains(token),
          )
          for
            (output, with_text) in [
              (
                (
                  {
                    "title": "first",
                    "summary": "new " + token,
                    "text": "detail " + token,
                  } : Json),
                true,
              ),
              (
                ({ "title": "replacement", "summary": "replaced" } : Json),
                false,
              ),
            ] {
            let (status, changed) = @http_test.api_request(
              port,
              route,
              token,
              Some({ "output": output }),
              verb=Patch,
              prefix~,
            )
            assert_eq(status, 200)
            assert_false(changed.stringify().contains(token))
            guard changed
              is {
                "name": "coverage",
                "status": "in_progress",
                "output": Object(current),
                ..
              } else {
              fail("partial update lost fields")
            }
            assert_eq(current.contains("text"), with_text)
            assert_eq(
              current.get("title"),
              if output is { "title": title, .. } {
                Some(title)
              } else {
                None
              },
            )
          }
          for
            invalid in [
              ({ "name": "renamed" } : Json),
              { "name": token },
              { "status": "unknown" },
              { "conclusion": "unknown" },
              { "conclusion": Json::null() },
              { "status": 1 },
              { "output": [] },
              { "output": { "title": "missing summary" } },
              { "output": { "title": "t", "summary": "s", "extra": "invalid" } },
              { "output": { "title": "t".repeat(201), "summary": "s" } },
              { "output": { "title": "t", "summary": "s".repeat(65536) } },
              {
                "output": {
                  "title": "t",
                  "summary": "s",
                  "text": "t".repeat(65536),
                },
              },
            ] {
            assert_eq(
              @http_test.api_request(
                port,
                route,
                token,
                Some(invalid),
                verb=Patch,
                prefix~,
              ).0,
              422,
            )
          }

          assert_eq(
            @http_test.api_request(
              port,
              "/repos/alice/demo/check-runs/" + check_id.to_string(),
              token,
              Some({ "conclusion": "success" }),
              verb=Patch,
              prefix~,
            ).0,
            200,
          )

          let (_, completed) = @http_test.api_request(
            port,
            route,
            token,
            Some({}),
            verb=Patch,
            prefix~,
          )
          assert_true(
            completed
            is {
              "status": "completed",
              "conclusion": "success",
              "output": { "title": "replacement", "summary": "replaced", .. },
              ..
            },
          )
          // Omitted conclusion keeps the old value; explicit empty clears it.
          assert_eq(
            @http_test.api_request(
              port,
              route,
              token,
              Some({ "status": "in_progress" }),
              verb=Patch,
              prefix~,
            ).0,
            422,
          )
          let (status, restarted) = @http_test.api_request(
            port,
            route,
            token,
            Some({ "status": "in_progress", "conclusion": "" }),
            verb=Patch,
            prefix~,
          )
          assert_eq(status, 200)
          assert_true(
            restarted is { "status": "in_progress", "conclusion": Null, .. },
          )
          let (_, completed) = @http_test.api_request(
            port,
            route,
            token,
            Some({ "conclusion": "success" }),
            verb=Patch,
            prefix~,
          )
          assert_true(
            completed is { "status": "completed", "conclusion": "success", .. },
          )
          assert_eq(
            @http_test.api_request(
              port,
              "/repos/alice/demo/check-runs",
              token,
              Some({ "name": "wrong", "head_sha": "f".repeat(40) }),
              prefix~,
            ).0,
            422,
          )
          assert_eq(
            @http_test.api_request(
              port,
              "/repos/bob/demo/check-runs",
              token,
              Some(fields),
              prefix~,
            ).0,
            403,
          )
          let (listed, checks) = @http_test.api_request(
            port,
            "/repos/alice/demo/commits/" + sha + "/check-runs",
            token,
            None,
            prefix~,
          )
          assert_eq(listed, 200)
          assert_true(checks.stringify().contains("\"writer\""))
          if i == 0 {
            for j in 1..<100 {
              assert_eq(
                @http_test.api_request(
                  port,
                  "/repos/alice/demo/check-runs",
                  token,
                  Some({ "name": "bounded-" + j.to_string(), "head_sha": sha }),
                  prefix~,
                ).0,
                201,
              )
            }
            assert_eq(
              @http_test.api_request(
                port,
                "/repos/alice/demo/check-runs",
                token,
                Some({ "name": "overflow", "head_sha": sha }),
                prefix~,
              ).0,
              422,
            )
            let (status, last) = @http_test.api_request(
              port,
              "/repos/alice/demo/commits/" +
              sha +
              "/check-runs?page=100&per_page=1",
              token,
              None,
              prefix~,
            )
            assert_eq(status, 200)
            assert_true(
              last
              is {
                "total_count": 100,
                "check_runs": Array([{ "name": "coverage", .. }]),
                ..
              },
            )
            first_check = check_id
            first_token = token
          } else {
            assert_eq(
              @http_test.api_request(
                port,
                "/repos/alice/demo/check-runs/" + first_check.to_string(),
                token,
                Some({ "conclusion": "failure" }),
                verb=Patch,
                prefix~,
              ).0,
              403,
            )
          }
        }
      }
      for state in ["running", "success"] {
        ignore(
          c.update_step(id, lease, {
            version: 1,
            step_id: "check",
            report: if state == "running" {
              Running
            } else {
              Finished(Success)
            },
          }),
        )
      }
      ignore(
        c.complete(id, lease, {
          version: 1,
          conclusion: "success",
          last_log_sequence: "0",
          outputs: Map([]),
        }),
      )
    }
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/pulls/" + mr.number.to_string(),
        first_token,
        Some({ "title": "expired" }),
        verb=Patch,
        prefix="/api/v3",
      ).0,
      401,
    )
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/check-runs/" + first_check.to_string(),
        first_token,
        Some({ "conclusion": "failure" }),
        verb=Patch,
        prefix="/api/v3",
      ).0,
      401,
    )
    assert_eq(
      @collaboration.require_merge_request(pool, scope, mr.number).title,
      "Updated via job",
    )
  })
}

///|
async test "workflow job API returns matrix names and real failures to an actions read job" {
  @repo_test.with_repository_test_app(github_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let workflow =
      #|name: Matrix
      #|on: workflow_dispatch
      #|jobs:
      #|  lint:
      #|    name: lint [${{ matrix.channel }}]
      #|    runs-on: [self-hosted, linux]
      #|    continue-on-error: true
      #|    permissions: {checks: write}
      #|    strategy:
      #|      matrix:
      #|        channel: [latest, nightly]
      #|    steps:
      #|      - id: check
      #|        run: exit 1
      #|  gate:
      #|    needs: lint
      #|    runs-on: [self-hosted, linux]
      #|    permissions: {actions: read}
      #|    steps:
      #|      - run: echo gate
    ignore(@test_support.workflow_commit(repo.git_dir(root), workflow))
    let run = @pipeline.create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let c = @runtime.Coordinator::new(pool)
    let provider = @identity.random_hex(32)
    ignore(
      c.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "job-status-api",
        provider,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let path = "/repos/alice/demo/actions/runs/\{run.public_id}/jobs"
    let mut expired = ""
    for index in 0..<3 {
      let lease = @identity.random_hex(32)
      let execution = @identity.random_hex(16)
      let assignment = c
        .claim(provider, {
          version: 1,
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: @identity.random_hex(16),
          attempt_token: lease,
          runner_os: None,
          environments: None,
        })
        .unwrap()
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(c.start(id, lease, 1, execution_id=execution))
      if index < 2 {
        if index == 0 {
          let token = c.api_runtime(id, lease, {
              version: 1,
              execution_id: execution,
            }).token
          assert_eq(
            @http_test.api_request(port, path, token, None, prefix="/api/v3").0,
            403,
          )
          expired = token
        }
        ignore(
          c.complete(id, lease, {
            version: 1,
            conclusion: "failure",
            last_log_sequence: "0",
            outputs: Map([]),
          }),
        )
        continue
      }
      let token = c.api_runtime(id, lease, {
          version: 1,
          execution_id: execution,
        }).token
      let (status, results) = @http_test.api_request(
        port,
        path,
        token,
        None,
        prefix="/api/v3",
      )
      assert_eq(status, 200, msg=results.stringify())
      assert_true(
        results
        is {
          "total_count": 3,
          "jobs": Array(
            [
              {
                "name": "lint [latest]",
                "conclusion": "failure",
                "status": "completed",
                ..
              },
              {
                "name": "lint [nightly]",
                "conclusion": "failure",
                "status": "completed",
                ..
              },
              {
                "name": "gate",
                "conclusion": Null,
                "status": "in_progress",
                ..
              },
            ],
          ),
          ..
        },
      )
      let (status, page) = @http_test.api_request(
        port,
        path + "?page=2&per_page=1",
        token,
        None,
        prefix="/api/v3",
      )
      assert_eq(status, 200, msg=page.stringify())
      assert_true(
        page
        is {
          "total_count": 3,
          "jobs": Array([{ "name": "lint [nightly]", .. }]),
          ..
        },
      )
      let (response, _) = @http.get(
        "http://127.0.0.1:\{port}/api/v3\{path}?per_page=2",
        headers={ "Authorization": "Bearer " + token },
      )
      assert_eq(response.code, 200)
      assert_eq(
        response.headers.get("Link"),
        Some(
          "<https://moonhub.test/api/v3\{path}?page=2&per_page=2>; rel=\"next\"",
        ),
      )
      assert_eq(
        @http_test.api_request(port, path, expired, None, prefix="/api/v3").0,
        401,
      )
      assert_eq(
        @http_test.api_request(
          port,
          path.replace_all(old="/alice/", new="/bob/"),
          token,
          None,
          prefix="/api/v3",
        ).0,
        403,
      )
    }
  })
}

///|
async test "packages: write job token publishes fixture versions and rejects read-only expired and out-of-scope tokens" {
  @repo_test.with_repository_test_app(github_test_module, (port, pool, root, _) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let sha = @test_support.workflow_commit(
      repo.git_dir(root),
      @test_support.single_job_workflow + "\npermissions: {packages: write}",
    )
    let c = @runtime.Coordinator::new(pool)
    ignore(
      c.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "pkg-api",
        "e".repeat(64),
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let run = @pipeline.create_run(
      pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
    )
    let lease = "f1".repeat(32)
    let claim = c
      .claim("e".repeat(64), {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "c1".repeat(16),
        attempt_token: lease,
        runner_os: None,
        environments: None,
      })
      .unwrap()
    let attempt_id = @runtime.parse_attempt_id(claim.attempt_id)
    ignore(c.start(attempt_id, lease, 1, execution_id="d".repeat(32)))
    let pkg_token = c.api_runtime(attempt_id, lease, {
        version: 1,
        execution_id: "d".repeat(32),
      }).token

    // Publish a fixture version to an authorized scope (@alice/fixture-pkg)
    let payload : Json = {
      "package_type": "moonbit",
      "name": "@alice/fixture-pkg",
      "version": "0.1.0",
      "content_base64": "aGVsbG8tcGFja2FnZQ==",
      "metadata": { "note": "secret=" + pkg_token },
    }
    let (status, created) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages",
      pkg_token,
      Some(payload),
      prefix="/api/v3",
    )
    assert_eq(status, 201, msg=created.stringify())
    assert_false(created.stringify().contains(pkg_token))
    assert_true(
      created
      is {
        "package_type": String("moonbit"),
        "name": String("@alice/fixture-pkg"),
        "version": String("0.1.0"),
        "size_bytes": Number(13.0, ..),
        "published_by_job": {
          "run_id": Number(recorded_run_id, ..),
          "run_number": Number(recorded_run_number, ..),
          "job_key": String("build"),
          "attempt_id": Number(recorded_attempt_id, ..),
          "commit_sha": String(recorded_sha),
          ..
        },
        ..
      } &&
      recorded_run_id.to_int64() == run.id.0 &&
      recorded_run_number.to_int64() == run.number.0 &&
      recorded_attempt_id.to_int64() == attempt_id.0 &&
      recorded_sha == sha,
      msg=created.stringify(),
    )

    // Also publish an unscoped fixture package and read back via GET list and single-version route
    let (status2, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages",
      pkg_token,
      Some({
        "package_type": "generic",
        "name": "demo-fixture",
        "version": "1.0.0",
        "content_base64": "Zml4dHVyZQ==",
      }),
      prefix="/api/v3",
    )
    assert_eq(status2, 201)

    // Duplicate version rejected (422)
    let (dup_status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages",
      pkg_token,
      Some(payload),
      prefix="/api/v3",
    )
    assert_eq(dup_status, 422)

    // Out-of-scope package owner (@bob/fixture-pkg) rejected (403)
    let (wrong_scope_status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages",
      pkg_token,
      Some({
        "package_type": "moonbit",
        "name": "@bob/fixture-pkg",
        "version": "0.1.0",
        "content_base64": "aGVsbG8=",
      }),
      prefix="/api/v3",
    )
    assert_eq(wrong_scope_status, 403)

    // Out-of-scope repository (/repos/bob/demo/packages) rejected (403)
    let (wrong_repo_status, _) = @http_test.api_request(
      port,
      "/repos/bob/demo/packages",
      pkg_token,
      Some(payload),
      prefix="/api/v3",
    )
    assert_eq(wrong_repo_status, 403)

    // GET list & version endpoints return published fixture and job provenance
    let (list_status, list_json) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages",
      pkg_token,
      None,
      prefix="/api/v3",
    )
    assert_eq(list_status, 200, msg=list_json.stringify())
    assert_true(list_json is { "total_count": Number(2.0, ..), .. })
    let (get_status, get_json) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages/generic/demo-fixture/versions/1.0.0",
      pkg_token,
      None,
      prefix="/api/v3",
    )
    assert_eq(get_status, 200, msg=get_json.stringify())
    assert_true(
      get_json
      is {
        "name": String("demo-fixture"),
        "version": String("1.0.0"),
        "published_by_job": { "job_key": String("build"), .. },
        ..
      },
    )

    // Complete attempt -> token is now expired/invalid and cannot publish (401)
    for state in ["running", "success"] {
      ignore(
        c.update_step(attempt_id, lease, {
          version: 1,
          step_id: "check",
          report: if state == "running" {
            Running
          } else {
            Finished(Success)
          },
        }),
      )
    }
    ignore(
      c.complete(attempt_id, lease, {
        version: 1,
        conclusion: "success",
        last_log_sequence: "0",
        outputs: Map([]),
      }),
    )
    let (expired_status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages",
      pkg_token,
      Some({
        "package_type": "generic",
        "name": "demo-fixture",
        "version": "1.0.1",
        "content_base64": "Zml4dHVyZQ==",
      }),
      prefix="/api/v3",
    )
    assert_eq(expired_status, 401)

    // Read-only job token (contents: read) cannot publish (403)
    ignore(
      @test_support.workflow_commit(
        repo.git_dir(root),
        @test_support.single_job_workflow + "\npermissions: {contents: read}",
      ),
    )
    ignore(
      @pipeline.create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      ),
    )
    let ro_lease = "f2".repeat(32)
    let ro_claim = c
      .claim("e".repeat(64), {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: "c2".repeat(16),
        attempt_token: ro_lease,
        runner_os: None,
        environments: None,
      })
      .unwrap()
    let ro_id = @runtime.parse_attempt_id(ro_claim.attempt_id)
    ignore(c.start(ro_id, ro_lease, 1, execution_id="e".repeat(32)))
    let ro_token = c.api_runtime(ro_id, ro_lease, {
        version: 1,
        execution_id: "e".repeat(32),
      }).token
    let (ro_status, _) = @http_test.api_request(
      port,
      "/repos/alice/demo/packages",
      ro_token,
      Some({
        "package_type": "generic",
        "name": "demo-fixture",
        "version": "1.0.2",
        "content_base64": "Zml4dHVyZQ==",
      }),
      prefix="/api/v3",
    )
    assert_eq(ro_status, 403)
    // Read-only job token CAN still read published packages (200)
    assert_eq(
      @http_test.api_request(
        port,
        "/repos/alice/demo/packages",
        ro_token,
        None,
        prefix="/api/v3",
      ).0,
      200,
    )
  })
}
