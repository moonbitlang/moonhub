///|
async test "untrusted MR checks cannot access repository secrets over Runner HTTP API while trusted dispatch can" {
  @repo_test.with_repository_test_app(runner_test_module, (port, pool, root, _) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let git_dir = repo.git_dir(root)
    let alice = @identity.active_user_by_name(pool, "alice")
    let scope = @repository.repository_scope(pool, alice, repo)
    let secret_value = "stage2-secret-value-xyz"

    // 1. Seed a workflow with a secret step on `master` and save repository secret DEPLOY_TOKEN.
    let trusted_workflow =
      #|name: Build
      #|on: [workflow_dispatch, pull_request]
      #|jobs:
      #|  build:
      #|    runs-on: self-hosted
      #|    steps:
      #|      - id: use_secret
      #|        env:
      #|          TOKEN: ${{ secrets.DEPLOY_TOKEN }}
      #|        run: echo ok
    let base = @test_support.workflow_commit(git_dir, trusted_workflow)
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/master", base]),
    )
    let _ = @runtime.save_secret(
      pool,
      root,
      alice,
      scope,
      "DEPLOY_TOKEN",
      Some(secret_value),
      "master",
      ".github/workflows/build.yml",
      0L,
    )

    // 2. Also create a feature branch for an MR targeting `master` with a clean workflow
    //    (so an MR check attempt actually starts running and can probe `/attempts/:id/secrets`).
    let pr_clean_workflow =
      #|name: Build
      #|on: [pull_request]
      #|jobs:
      #|  build:
      #|    runs-on: self-hosted
      #|    steps:
      #|      - id: probe
      #|        run: echo pr
    let pr_blob = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input=pr_clean_workflow,
      )
      .trim()
      .to_owned()
    let wf_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="100644 blob \{pr_blob}\tbuild.yml\n",
      )
      .trim()
      .to_owned()
    let gh_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{wf_tree}\tworkflows\n",
      )
      .trim()
      .to_owned()
    let readme = @gitops.merge_git(
        git_dir,
        ["hash-object", "-w", "--stdin"],
        input="pr change\n",
      )
      .trim()
      .to_owned()
    let pr_tree = @gitops.merge_git(
        git_dir,
        ["mktree"],
        input="040000 tree \{gh_tree}\t.github\n100644 blob \{readme}\tREADME.md\n",
      )
      .trim()
      .to_owned()
    let pr_sha = @gitops.merge_git(git_dir, [
        "commit-tree", pr_tree, "-p", base, "-m", "PR commit",
      ])
      .trim()
      .to_owned()
    ignore(
      @gitops.merge_git(git_dir, ["update-ref", "refs/heads/feature", pr_sha]),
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
        ],
        allow_self_approval: false,
        merge_queue: Clear,
      }),
      check_policy="candidate",
    )
    ignore(
      @collaboration.create_merge_request(
        pool, scope, git_dir, alice, "Untrusted PR secret test", "", "feature", "master",
        false,
      ),
    )
    // Compute candidate comparison and schedule the MR check run.
    ignore(@db_test.poll_merge_checks_now(pool))
    while @collaboration.refresh_next_merge_request(
            pool,
            root,
            request_run_cancellation=@pipeline.request_merge_check_run_cancellation,
          ) {

    }
    assert_true(@pipeline.run_next_merge_check(pool, root))

    let coordinator = @runtime.Coordinator::new(pool)
    let provider_tok = @identity.random_hex(32)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "secrets-iso",
        provider_tok,
        ["self-hosted", "linux"],
        [repo],
      ),
    )

    // Claim and start the MR check attempt and verify `/attempts/:id/secrets` returns 403.
    let pr_lease = @identity.random_hex(32)
    guard coordinator.claim(provider_tok, {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token: pr_lease,
        runner_os: None,
        environments: None,
      })
      is Some(pr_assignment) else {
      let runs = @runtime.list_runs(pool, alice, repo)
      fail("expected PR check assignment; runs=\{runs.length()}")
    }
    let pr_attempt = @runtime.parse_attempt_id(pr_assignment.attempt_id)
    let pr_exec = @identity.random_hex(16)
    ignore(coordinator.start(pr_attempt, pr_lease, 1, execution_id=pr_exec))
    ignore(
      coordinator.update_step(pr_attempt, pr_lease, {
        version: 1,
        step_id: "probe",
        report: Running,
      }),
    )
    let (pr_secret_status, pr_secret_body) = @http_test.runner_post_json(
      port,
      "/attempts/\{pr_assignment.attempt_id}/secrets",
      ({ "version": 1, "execution_id": pr_exec, "step_id": "probe" } : Json).stringify(),
      token=pr_lease,
    )
    assert_eq(pr_secret_status, 403)
    assert_false(pr_secret_body.stringify().contains(secret_value))

    // Now trigger an authorized `workflow_dispatch` on `master` and verify it DOES receive the secret.
    let trusted_provider = @identity.random_hex(32)
    ignore(
      coordinator.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "secrets-iso-trusted",
        trusted_provider,
        ["self-hosted", "linux"],
        [repo],
      ),
    )
    ignore(
      @pipeline.create_run(
        pool, root, alice, repo, "master", ".github/workflows/build.yml",
      ),
    )
    let trusted_lease = @identity.random_hex(32)
    guard coordinator.claim(trusted_provider, {
        version: 1,
        assignment_version: 20,
        capabilities: [
          "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
          "secrets", "reports", "containers",
        ],
        request_id: @identity.random_hex(16),
        attempt_token: trusted_lease,
        runner_os: None,
        environments: None,
      })
      is Some(trusted_assignment) else {
      fail("expected trusted dispatch assignment")
    }
    let trusted_attempt = @runtime.parse_attempt_id(
      trusted_assignment.attempt_id,
    )
    let trusted_exec = @identity.random_hex(16)
    ignore(
      coordinator.start(
        trusted_attempt,
        trusted_lease,
        1,
        execution_id=trusted_exec,
      ),
    )
    ignore(
      coordinator.update_step(trusted_attempt, trusted_lease, {
        version: 1,
        step_id: "use_secret",
        report: Running,
      }),
    )
    let (ok_status, ok_body) = @http_test.runner_post_json(
      port,
      "/attempts/\{trusted_assignment.attempt_id}/secrets",
      (
        { "version": 1, "execution_id": trusted_exec, "step_id": "use_secret" } :
        Json).stringify(),
      token=trusted_lease,
    )
    assert_eq(ok_status, 200)
    assert_true(ok_body.stringify().contains(secret_value))
  })
}
