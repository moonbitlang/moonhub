///|
async test "CI Git reruns fetch the original commit after the source branch moves" {
  @repo_test.with_repository_test_app(git_test_module, (port, pool, root, _) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let workflow = @test_support.single_job_workflow.replace_all(
      old="run: echo fixture",
      new="uses: actions/checkout@v5",
    )
    let sha = @test_support.workflow_commit(dir, workflow)
    let original = @pipeline.create_run(
      pool, root, alice, repo, "pipeline", ".github/workflows/build.yml",
    )
    let c = @runtime.Coordinator::new(pool)
    let provider = @identity.random_hex(32)
    ignore(
      c.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "ci-git",
        provider,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    let moved = @test_support.workflow_commit(
      dir, @test_support.single_job_workflow,
    )
    assert_true(moved != sha)
    for replay in [false, true] {
      if replay {
        let rerun = @pipeline.rerun_run(
          pool,
          root,
          alice,
          repo,
          original.number,
        )
        assert_eq(rerun.commit_sha, sha)
      }
      let attempt = @identity.random_hex(32)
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
          attempt_token: attempt,
          runner_os: None,
          environments: None,
        })
        .unwrap()
      assert_eq(assignment.commit_sha, sha)
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      ignore(c.start(id, attempt, 1, execution_id=execution))
      let grant = c.source_runtime(id, attempt, {
        version: 1,
        execution_id: execution,
      })
      let auth = "Basic " +
        @base64.encode(@utf8.encode("x-access-token:" + grant.token))
      let url = "http://127.0.0.1:\{port}/-/ci-source/\{id}/alice/demo.git"
      let checkout = @fs.tmpdir(prefix="moonhub-pinned-rerun-")
      defer @fs.remove(checkout, recursive=true)
      assert_eq(@process.run("git", ["init", "--quiet", checkout]).exit_code, 0)
      let output_result = @process.run(
        "git",
        ["-C", checkout, "fetch", "--depth=1", "--no-tags", url, sha],
        extra_env={
          "GIT_CONFIG_COUNT": "1",
          "GIT_CONFIG_KEY_0": "http.extraHeader",
          "GIT_CONFIG_VALUE_0": "Authorization: " + auth,
        },
        stdout=Collect,
        stderr=DuplicateStdout,
      )
      let code = output_result.exit_code
      assert_eq(code, 0, msg=output_result.stdout_text())
      assert_eq(
        @gitops.merge_git(checkout + "/.git", ["rev-parse", "FETCH_HEAD"]).trim(),
        sha,
      )
      ignore(
        c.complete(id, attempt, {
          version: 1,
          conclusion: "failure",
          last_log_sequence: "0",
          outputs: Map([]),
        }),
      )
    }
  })
}
