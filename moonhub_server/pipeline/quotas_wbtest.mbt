///|
async test "active CI concurrency quotas bound queued/running runs per repository and per user" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let repo_a : @domain.RepoId = { owner: "alice", name: "demo", }
    let repo_b : @domain.RepoId = { owner: "alice", name: "second", }
    let repo_bob : @domain.RepoId = { owner: "bob", name: "other", }
    @repository.create_managed_repository(pool, root, repo_b, "private", false)
    @repository.create_managed_repository(
      pool, root, repo_bob, "private", false,
    )
    for r in [repo_a, repo_b, repo_bob] {
      ignore(
        @test_support.workflow_commit(
          r.git_dir(root),
          @test_support.single_job_workflow,
        ),
      )
    }
    @env.set_env_var("MOONHUB_MAX_ACTIVE_RUNS_PER_REPO", "2")
    @env.set_env_var("MOONHUB_MAX_ACTIVE_RUNS_PER_USER", "3")
    defer {
      @env.unset_env_var("MOONHUB_MAX_ACTIVE_RUNS_PER_REPO")
      @env.unset_env_var("MOONHUB_MAX_ACTIVE_RUNS_PER_USER")
    }

    // Per-repo limit = 2: third concurrent active run in alice/demo is rejected.
    let run1 = create_run(
      pool, root, alice, repo_a, "pipeline", ".github/workflows/build.yml",
    )
    ignore(
      create_run(
        pool, root, alice, repo_a, "pipeline", ".github/workflows/build.yml",
      ),
    )
    try
      ignore(
        create_run(
          pool, root, alice, repo_a, "pipeline", ".github/workflows/build.yml",
        ),
      )
    catch {
      @domain.Forbidden(message~) => assert_true(message.contains("repository"))
      err => raise err
    } noraise {
      _ => fail("expected per-repository active run quota rejection")
    }

    // Per-user limit = 3: Alice can start 1 run in repo_b (total 3), then 4th fails across repos.
    ignore(
      create_run(
        pool, root, alice, repo_b, "pipeline", ".github/workflows/build.yml",
      ),
    )
    try
      ignore(
        create_run(
          pool, root, alice, repo_b, "pipeline", ".github/workflows/build.yml",
        ),
      )
    catch {
      @domain.Forbidden(message~) => assert_true(message.contains("user"))
      err => raise err
    } noraise {
      _ => fail("expected per-user active run quota rejection")
    }

    // Another user (bob) in his own repository is unaffected by Alice's quota.
    ignore(
      create_run(
        pool, root, bob, repo_bob, "pipeline", ".github/workflows/build.yml",
      ),
    )

    // Cancelling one of Alice's active runs in repo_a frees both repo and user slots.
    let coordinator = @runtime.Coordinator::new(pool)
    ignore(coordinator.cancel_run(alice, repo_a, run1.number))
    ignore(
      create_run(
        pool, root, alice, repo_a, "pipeline", ".github/workflows/build.yml",
      ),
    )
  })
}
