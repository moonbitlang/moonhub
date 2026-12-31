///|
async test "native reports persist combined summaries and annotations with safe authorized run rendering" {
  @repo_test.with_repository_test_app(app_module, (port, pool, root, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    @test_support.with_runner_workspace((_, launcher, workspace) => {
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let actor = @identity.active_user_by_name(pool, "alice")
      ignore(
        @test_support.workflow_commit(
          repo.git_dir(root),
          @web_testkit.report_test_workflow,
        ),
      )
      let run = @pipeline.create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      )
      let c = @runtime.Coordinator::new(pool)
      ignore(
        c.create_provider(
          @identity.active_user_by_name(pool, "admin"),
          "reports",
          "a".repeat(64),
          ["self-hosted", "linux"],
          [repo],
        ),
      )
      let lease = "b".repeat(64)
      let a = c
        .claim("a".repeat(64), {
          version: 1,
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: "c".repeat(32),
          attempt_token: lease,
          runner_os: None,
          environments: None,
        })
        .unwrap()
      assert_eq(a.version, @protocol.assignment_version)
      let node_result = @process.run(
        "node",
        ["-p", "process.execPath"],
        stdout=Collect,
        stderr=DuplicateStdout,
      )
      let code = node_result.exit_code
      assert_eq(code, 0)
      let result = @runner.run(
        a,
        lease,
        {
          server: "http://127.0.0.1:\{port}",
          workspace,
          launcher,
          allow_http: true,
          mode: UnsafeLocal,
          heartbeat_ms: 50,
        },
        action_node=node_result.stdout_text().trim().to_owned(),
        action_runtime=@fs.realpath(
          "../moonhub_runner_runtime/runner/actions/runtime.mjs",
        ),
      )
      assert_eq(
        result.conclusion,
        "success",
        msg=ToJson::to_json(result).stringify(),
      )
      let report = @runtime.Coordinator::new(pool).read_report(
        actor,
        repo,
        run.number,
        @runtime.parse_attempt_id(a.attempt_id),
      )
      assert_eq(report.entries.length(), 2)
      assert_true(report.entries[0].summary.contains("## First summary"))
      assert_true(report.entries[1].summary.contains("## Second summary"))
      assert_false(
        ToJson::to_json(report).stringify().contains("report-secret"),
      )
      assert_eq(report.entries[0].annotations[0].severity, "error")
      assert_eq(report.entries[0].annotations[0].end_line, 14)
      let path = "/alice/demo/pipelines/" + run.number.to_string()
      let (response, body) = @http_test.http_get_path_with_cookie(
        port, path, alice,
      )
      assert_eq(response.code, 200)
      assert_true(body.contains("Step summary"))
      assert_true(body.contains("Second summary"))
      assert_true(body.contains("src/main.mbt"))
      assert_true(body.contains("line 12–14"))
      assert_true(body.contains("column 8–5"))
      assert_true(body.contains("data-annotation-severity=\"error\""))
      assert_false(body.contains("<script>alert("))
      assert_false(body.contains("href=\"javascript:"))
      assert_false(body.contains("report-secret"))
      assert_eq(
        @http_test.http_get_path_with_cookie(port, path, bob).0.code,
        404,
      )
      let rerun = @pipeline.rerun_run(pool, root, actor, repo, run.number)
      assert_eq(
        @runtime.Coordinator::new(pool).read_report(
          actor,
          repo,
          run.number,
          @runtime.parse_attempt_id(a.attempt_id),
        ),
        report,
      )
      let (_, body) = @http_test.http_get_path_with_cookie(
        port,
        "/alice/demo/pipelines/" + rerun.number.to_string(),
        alice,
      )
      assert_false(body.contains("First summary"))
    })
  })
}
