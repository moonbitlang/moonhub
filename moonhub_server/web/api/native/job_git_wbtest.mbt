///|
async test "job Git smart HTTP pushes obey protected refs live scope and nonrecursive events on the native mount" {
  let binary = @fs.realpath(
    "../_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe",
  )
  @repo_test.with_repository_test_app(
    native_test_module,
    (port, pool, root, _) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let repo : @domain.RepoId = { owner: "alice", name: "demo", }
      let workflow = @test_support.single_job_workflow +
        "\npermissions: {contents: write}"
      let sha = @test_support.workflow_commit(repo.git_dir(root), workflow)
      ignore(
        @pipeline.create_run(
          pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
        ),
      )
      let c = @runtime.Coordinator::new(pool)
      ignore(
        c.create_provider(
          @identity.active_user_by_name(pool, "admin"),
          "job-git",
          "c".repeat(64),
          ["self-hosted", "linux"],
          [repo],
        ),
      )
      let assignment = c
        .claim("c".repeat(64), {
          environments: None,
          runner_os: None,
          version: 1,
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: "a".repeat(32),
          attempt_token: "d".repeat(64),
        })
        .unwrap()
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(c.start(id, "d".repeat(64), 1, execution_id="e".repeat(32)))
      let grant = c.api_runtime(id, "d".repeat(64), {
        version: 1,
        execution_id: "e".repeat(32),
      })
      @repository.set_pipeline_push_enabled(pool, root, actor, repo, true)
      @collaboration.save_branch_rule(
        pool,
        @repository.repository_scope(pool, actor, repo),
        repo.git_dir(root),
        actor,
        "master",
        Protect({
          approvals: 0L,
          checks: [],
          allow_self_approval: false,
          merge_queue: Clear,
        }),
      )
      for prefix in ["/-/api/v1"] {
        @async.with_task_group(group => {
          let (stdin, writer) = @process.write_to_process()
          defer stdin.close()
          defer writer.close()
          group.spawn_bg(() => {
            writer.text.write(
              (
                {
                  "port": port,
                  "prefix": prefix,
                  "token": grant.token,
                  "source": repo.git_dir(root),
                  "sha": sha,
                } : Json).stringify(),
            )
            writer.close()
          })
          let stdout_result = @process.run(
            "node",
            ["../scripts/job-git-smoke.mjs"],
            stdin=Shared(stdin),
            stdout=Collect,
            stderr=Collect,
          )
          let code = stdout_result.exit_code
          assert_eq(code, 0, msg=stdout_result.stderr_text())
          assert_true(
            stdout_result.stdout_text().contains("JOB_GIT_PUSH_AND_POLICY_OK"),
          )
        })
      }
      assert_eq((@db_test.ref_event_total(pool) : Int64), 0L)
      for state in ["running", "success"] {
        ignore(
          c.update_step(id, "d".repeat(64), {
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
        c.complete(id, "d".repeat(64), {
          version: 1,
          conclusion: "success",
          last_log_sequence: "0",
          outputs: Map([]),
        }),
      )
      @async.with_task_group(group => {
        let (stdin, writer) = @process.write_to_process()
        defer stdin.close()
        defer writer.close()
        group.spawn_bg(() => {
          writer.text.write(
            (
              {
                "port": port,
                "prefix": "/-/api/v1",
                "token": grant.token,
                "source": repo.git_dir(root),
                "sha": sha,
                "denied": true,
              } : Json).stringify(),
          )
          writer.close()
        })
        let stderr_result = @process.run(
          "node",
          ["../scripts/job-git-smoke.mjs"],
          stdin=Shared(stdin),
          stdout=Collect,
          stderr=Collect,
        )
        let code = stderr_result.exit_code
        assert_eq(code, 0, msg=stderr_result.stderr_text())
      })
      let read_workflow = @test_support.single_job_workflow +
        "\npermissions: {contents: read}"
      ignore(@test_support.workflow_commit(repo.git_dir(root), read_workflow))
      ignore(
        @pipeline.create_run(
          pool, root, actor, repo, "pipeline", ".github/workflows/build.yml",
        ),
      )
      let read_assignment = c
        .claim("c".repeat(64), {
          environments: None,
          runner_os: None,
          version: 1,
          assignment_version: 20,
          capabilities: [
            "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
            "secrets", "reports", "containers",
          ],
          request_id: "b".repeat(32),
          attempt_token: "f".repeat(64),
        })
        .unwrap()
      let read_id = @runtime.parse_attempt_id(read_assignment.attempt_id)
      ignore(c.start(read_id, "f".repeat(64), 1, execution_id="f".repeat(32)))
      let read_grant = c.api_runtime(read_id, "f".repeat(64), {
        version: 1,
        execution_id: "f".repeat(32),
      })
      assert_eq(
        @http_test.api_request(
          port,
          "/repos/alice/demo/git/info/refs?service=git-receive-pack",
          read_grant.token,
          None,
          prefix="/-/api/v1",
        ).0,
        403,
      )
    },
    job_git_binary=binary,
  )
}
