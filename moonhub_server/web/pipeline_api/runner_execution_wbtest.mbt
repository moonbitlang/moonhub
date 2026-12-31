///|
async fn source_status(
  port : Int32,
  id : @runtime.AttemptId,
  token : String,
  implicit_checkout~ : Bool = false,
) -> Int32 {
  let client = @http.ClientConnection("http://127.0.0.1:\{port}")
  defer client.close()
  let suffix = if implicit_checkout { "?format=archive" } else { "" }
  let response = client
    ..request(Get, "/-/runner-api/v1/attempts/\{id}/source\{suffix}", extra_headers={
      "Authorization": "Bearer " + token,
    })
    .end_request()
  let body = client.read_all()
  assert_true(response.headers.get("cache-control") is Some("no-store"))
  if response.code != 200 {
    assert_true(!@utf8.decode(body).contains(token))
  } else if implicit_checkout {
    assert_eq(response.headers.get("content-type"), Some("application/gzip"))
    let bytes = body
    assert_true(
      bytes.length() > 2 && bytes[0] == b'\x1f' && bytes[1] == b'\x8b',
    )
  }
  return response.code
}

///|
async test "pull request automatically runs built-in checkout against its merged snapshot" {
  @test_support.with_repository_test_data((pool, root) => {
    @test_support.with_runner_workspace((_, launcher, workspace) => {
      let node_result = @process.run(
        "node",
        ["-p", "process.execPath"],
        stdout=Collect,
        stderr=DuplicateStdout,
      )
      let code = node_result.exit_code
      assert_eq(code, 0)
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let branch = "feature/$(touch${IFS}injected);`touch${IFS}backtick`-${{github.sha}}"
      let workflow = @test_support.single_job_workflow
        .replace_all(
          old="on: workflow_dispatch",
          new="on: {pull_request: {types: [opened, synchronize, reopened]}}",
        )
        .replace_all(
          old="steps:\n",
          new="steps:\n      - uses: moonhub/checkout@v1\n",
        )
        .replace_all(
          old="echo fixture",
          new="test -f README.md; test ! -d .git; test \"$SHA\" = \"$GITHUB_SHA\"; test \"$REPO\" = alice/demo; test \"$EVENT\" = pull_request; test \"$BASE\" = master; printf '%s' \"$HEAD\" > head.txt; test ! -f injected; test ! -f backtick; grep -q live-output README.md; printf 'live-output\\n'; sleep 0.5; printf 'finished\\n'",
        )
        .replace_all(
          old="jobs:\n",
          new="env:\n  REPO: '${{ github.repository }}'\n  SHA: '${{ github.sha }}'\n  EVENT: '${{ github.event_name }}'\n  HEAD: '${{ github.head_ref }}'\n  BASE: '${{ github.base_ref }}'\njobs:\n",
        )
      let dir = repo.git_dir(root)
      let base = @test_support.workflow_commit(dir, workflow)
      ignore(@gitops.merge_git(dir, ["update-ref", "refs/heads/master", base]))
      ignore(
        @test_support.merge_test_commit(
          dir,
          branch,
          base,
          "live-output\n",
          preserve_files=true,
        ),
      )
      let actor = @identity.active_user_by_name(pool, "alice")
      let scope = @repository.repository_scope(pool, actor, repo)
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "MR checkout", "", branch, "master", false,
      )
      assert_true(@pipeline.run_next_merge_check(pool, root))
      let run = @runtime.list_runs(pool, actor, repo)[0]
      assert_eq(run.workflow_source, workflow)
      assert_eq(run.context.unwrap().head_ref, branch)
      assert_eq(run.context.unwrap().sha, run.commit_sha)
      let coordinator = test_services(pool)
      let provider_token = @identity.random_hex(32)
      let attempt_token = @identity.random_hex(32)
      ignore(
        coordinator.runtime.create_provider(
          @identity.active_user_by_name(pool, "admin"),
          "runner",
          provider_token,
          ["self-hosted", "linux"],
          [repo],
        ),
      )
      let assignment = coordinator.runtime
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
      let app = @moonback.App(
        Module(ctx => {
          ctx.mount(
            "/-/runner-api/v1",
            App(
              Module(child => {
                child.provide(@web_context.config_root, root)
                child.provide(
                  @web_context.pipeline_coordinator_key,
                  coordinator.runtime,
                )
                child.provide(
                  @web_context.pipeline_results_key,
                  coordinator.results,
                )
                child.provide(@web_context.pipeline_oidc_key, coordinator.oidc)
                child.use_(runner_api_module)
              }),
            ),
          )
        }),
      )
      defer app.close()
      @async.with_task_group(group => {
        let listener = @moonback.listen(port=0)
        let serving = group.spawn(() => app.serve(listener))
        defer serving.cancel()
        assert_eq(
          source_status(
            listener.local_addr().port.to_int(),
            @runtime.parse_attempt_id(assignment.attempt_id),
            provider_token,
          ),
          401,
        )
        assert_eq(
          source_status(
            listener.local_addr().port.to_int(),
            @runtime.parse_attempt_id(assignment.attempt_id),
            attempt_token,
          ),
          409,
        )
        let running = group.spawn(() => {
          @runner.run(
            assignment,
            attempt_token,
            {
              server: "http://127.0.0.1:\{listener.local_addr().port.to_int()}",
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
        })
        @async.with_timeout(6000, () => {
          while coordinator.runtime.read_log_page(
                  actor,
                  repo,
                  run.number,
                  @runtime.parse_attempt_id(assignment.attempt_id),
                ).chunks.is_empty() {
            @async.sleep(10)
          }
        })
        assert_true(
          @runtime.get_run(pool, actor, repo, run.number).state is Running,
        )
        assert_eq(
          source_status(
            listener.local_addr().port.to_int(),
            @runtime.parse_attempt_id(assignment.attempt_id),
            attempt_token,
            implicit_checkout=true,
          ),
          200,
        )
        let result = running.wait()
        assert_eq(result.conclusion, "success")
        assert_eq(
          source_status(
            listener.local_addr().port.to_int(),
            @runtime.parse_attempt_id(assignment.attempt_id),
            attempt_token,
            implicit_checkout=true,
          ),
          409,
        )
        assert_true(result.reported)
        assert_eq(@fs.read_text(workspace + "/repository/head.txt"), branch)
        assert_eq(
          @fs.read_text(workspace + "/repository/README.md"),
          "live-output\n",
        )
        assert_eq(
          @fs.read_text(workspace + "/repository/.github/workflows/build.yml"),
          workflow,
        )
        assert_eq(
          @collaboration.merge_checks(pool, mr)[0].conclusion,
          "success",
        )
        let logs = coordinator.runtime.read_log_page(
            actor,
            repo,
            run.number,
            @runtime.parse_attempt_id(assignment.attempt_id),
          ).chunks
          .map(chunk => chunk.text)
          .join("")
        assert_eq(
          logs,
          "Checked out pinned source " +
          assignment.commit_sha +
          "\nlive-output\nfinished\n",
        )
        assert_true(!logs.contains(attempt_token))
        let steps = coordinator.runtime.read_steps(
          actor,
          repo,
          run.number,
          @runtime.parse_attempt_id(assignment.attempt_id),
        )
        assert_eq(steps.length(), 2)
        assert_eq(steps[0].progress.state(), "success")
        assert_eq(steps[0].progress.exit_code(), 0)
        assert_eq(steps[1].progress.state(), "success")
        assert_eq(steps[1].progress.exit_code(), 0)
      })
    })
  })
}

///|
async test "duplicate runner is fenced while original receives remote cancellation" {
  @test_support.with_repository_test_data((pool, root) => {
    @test_support.with_runner_workspace((local_root, launcher, workspace) => {
      let node_result = @process.run(
        "node",
        ["-p", "process.execPath"],
        stdout=Collect,
        stderr=DuplicateStdout,
      )
      let code = node_result.exit_code
      assert_eq(code, 0)
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let source = @test_support.single_job_workflow.replace_all(
        old="echo fixture",
        new="touch ready; sleep 20; touch survivor",
      )
      ignore(@test_support.workflow_commit(repo.git_dir(root), source))
      let actor = @identity.active_user_by_name(pool, "alice")
      let run = @pipeline.create_run(
        pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
      )
      let coordinator = test_services(pool)
      let provider_token = @identity.random_hex(32)
      let attempt_token = @identity.random_hex(32)
      ignore(
        coordinator.runtime.create_provider(
          @identity.active_user_by_name(pool, "admin"),
          "runner",
          provider_token,
          ["self-hosted", "linux"],
          [repo],
        ),
      )
      let assignment = coordinator.runtime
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
      let app = @moonback.App(
        Module(ctx => {
          ctx.mount(
            "/-/runner-api/v1",
            App(
              Module(child => {
                child.provide(@web_context.config_root, root)
                child.provide(
                  @web_context.pipeline_coordinator_key,
                  coordinator.runtime,
                )
                child.provide(
                  @web_context.pipeline_results_key,
                  coordinator.results,
                )
                child.provide(@web_context.pipeline_oidc_key, coordinator.oidc)
                child.use_(runner_api_module)
              }),
            ),
          )
        }),
      )
      defer app.close()
      @async.with_task_group(group => {
        let listener = @moonback.listen(port=0)
        let serving = group.spawn(() => app.serve(listener))
        defer serving.cancel()
        let options : @runner.Options = {
          server: "http://127.0.0.1:\{listener.local_addr().port.to_int()}",
          workspace,
          launcher,
          allow_http: true,
          mode: UnsafeLocal,
          heartbeat_ms: 50,
        }
        let original = group.spawn(() => {
          @runner.run(
            assignment,
            attempt_token,
            options,
            action_node=node_result.stdout_text().trim().to_owned(),
            action_runtime=@fs.realpath(
              "../moonhub_runner_runtime/runner/actions/runtime.mjs",
            ),
          )
        })
        @async.with_timeout(6000, () => {
          while !@fs.exists(workspace + "/repository/ready") {
            @async.sleep(10)
          }
        })
        let other = local_root + "/other"
        @fs.mkdir(other)
        let duplicate = @runner.run(
          assignment,
          attempt_token,
          { ..options, workspace: other, },
          action_node=node_result.stdout_text().trim().to_owned(),
          action_runtime=@fs.realpath(
            "../moonhub_runner_runtime/runner/actions/runtime.mjs",
          ),
        )
        assert_eq(duplicate.conclusion, "lost")
        assert_true(!duplicate.reported)
        assert_true(!@fs.exists(other + "/repository/ready"))
        coordinator.runtime.cancel_run(actor, repo, run.number)
        let report = @async.with_timeout(6000, () => original.wait())
        assert_eq(report.conclusion, "cancelled")
        assert_true(report.reported)
        assert_true(!@fs.exists(workspace + "/repository/survivor"))
        assert_eq(
          coordinator.runtime.read_steps(
            actor,
            repo,
            run.number,
            @runtime.parse_attempt_id(assignment.attempt_id),
          )[0].progress.state(),
          "cancelled",
        )
      })
    })
  })
}
