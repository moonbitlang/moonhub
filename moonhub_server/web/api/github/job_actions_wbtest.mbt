///|
async test "job PR metadata and owned check writes enforce scopes commit identity lifetime on the compatibility surface" {
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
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
        let (status, _) = @web_testkit.api_request(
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
        let (status, created) = @web_testkit.api_request(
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
          let (status, unchanged) = @web_testkit.api_request(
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
            let (status, changed) = @web_testkit.api_request(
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
              @web_testkit.api_request(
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
            @web_testkit.api_request(
              port,
              "/repos/alice/demo/check-runs/" + check_id.to_string(),
              token,
              Some({ "conclusion": "success" }),
              verb=Patch,
              prefix~,
            ).0,
            200,
          )

          let (_, completed) = @web_testkit.api_request(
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
            @web_testkit.api_request(
              port,
              route,
              token,
              Some({ "status": "in_progress" }),
              verb=Patch,
              prefix~,
            ).0,
            422,
          )
          let (status, restarted) = @web_testkit.api_request(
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
          let (_, completed) = @web_testkit.api_request(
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
            @web_testkit.api_request(
              port,
              "/repos/alice/demo/check-runs",
              token,
              Some({ "name": "wrong", "head_sha": "f".repeat(40) }),
              prefix~,
            ).0,
            422,
          )
          assert_eq(
            @web_testkit.api_request(
              port,
              "/repos/bob/demo/check-runs",
              token,
              Some(fields),
              prefix~,
            ).0,
            403,
          )
          let (listed, checks) = @web_testkit.api_request(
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
                @web_testkit.api_request(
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
              @web_testkit.api_request(
                port,
                "/repos/alice/demo/check-runs",
                token,
                Some({ "name": "overflow", "head_sha": sha }),
                prefix~,
              ).0,
              422,
            )
            let (status, last) = @web_testkit.api_request(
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
              @web_testkit.api_request(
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
      @web_testkit.api_request(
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
      @web_testkit.api_request(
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
  @web_testkit.with_repository_test_app((port, pool, root, _, _) => {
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
            @web_testkit.api_request(port, path, token, None, prefix="/api/v3").0,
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
      let (status, results) = @web_testkit.api_request(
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
      let (status, page) = @web_testkit.api_request(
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
        @web_testkit.api_request(port, path, expired, None, prefix="/api/v3").0,
        401,
      )
      assert_eq(
        @web_testkit.api_request(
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
