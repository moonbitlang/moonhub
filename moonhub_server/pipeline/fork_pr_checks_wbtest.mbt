///|
async test "fork PR checks run pinned candidates under untrusted isolation without target secrets or write tokens" {
  @test_support.with_repository_test_data((pool, root) => {
    let admin = @identity.active_user_by_name(pool, "admin")
    let alice = @identity.active_user_by_name(pool, "alice")
    let bob = @identity.active_user_by_name(pool, "bob")
    let target_repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let target_scope = @repository.repository_scope(pool, alice, target_repo)
    // Make alice/demo public so external contributor bob can read and fork it without target write access.
    @repository.change_repository_visibility(
      pool,
      root,
      alice,
      target_repo,
      target_scope.id.0,
      "private",
      "public",
    )
    let target_dir = target_repo.git_dir(root)
    let fork_workflow =
      #|name: Fork CI
      #|on: pull_request
      #|jobs:
      #|  verify:
      #|    runs-on: [self-hosted, linux]
      #|    permissions:
      #|      contents: write
      #|      actions: read
      #|      pull-requests: write
      #|      checks: write
      #|      packages: write
      #|      id-token: write
      #|    steps:
      #|      - id: test
      #|        run: echo ok
      #|  write_only:
      #|    runs-on: [self-hosted, linux]
      #|    permissions:
      #|      contents: none
      #|      checks: write
      #|      pull-requests: write
      #|    steps:
      #|      - id: check
      #|        run: echo check
    let base = @test_support.workflow_commit(target_dir, fork_workflow)
    ignore(
      @gitops.merge_git(target_dir, ["update-ref", "refs/heads/master", base]),
    )

    // Store a sensitive target repository secret that fork code must never receive.
    ignore(
      @runtime.save_secret(
        pool,
        root,
        alice,
        target_scope,
        "DEPLOY_KEY",
        Some("super-secret-target-value"),
        "master",
        ".github/workflows/build.yml",
        0L,
      ),
    )

    // Bob forks alice/demo -> bob/demo and pushes a commit on feature-fork.
    let fork_scope = @repository.fork_repository(
      pool, root, bob, target_repo, "bob", "demo",
    ) catch {
      @domain.BadRequest(message~) =>
        fail("fork_repository BadRequest: " + message)
      err => raise err
    }
    assert_eq(
      @repository.fork_source_repository_id(pool, fork_scope.id),
      Some(target_scope.id),
    )
    let fork_dir = fork_scope.repo.git_dir(root)
    let head1 = @test_support.merge_test_commit(
      fork_dir,
      "feature-fork",
      base,
      "fork commit 1\n",
      preserve_files=true,
    )

    // Non-manager bob cannot change target repository's fork PR check policy.
    try
      @repository.set_fork_pr_check_policy(
        pool, root, bob, target_repo, "untrusted",
      )
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("non-manager changed fork PR check policy")
    }

    // Bob opens a fork PR against alice/demo:master while default policy is 'disabled'.
    let mr = @collaboration.create_fork_merge_request(
      pool, root, target_scope, fork_scope, bob, "Fork contribution", "adds change",
      "feature-fork", "master", false,
    )
    assert_eq(mr.source_repository_id, Some(fork_scope.id))
    assert_eq(mr.source_repository_owner, "bob")
    assert_eq(mr.source_repository_name, "demo")
    assert_eq(mr.head_sha, Some(head1))

    // Under default 'disabled' policy, run_next_merge_check must NOT start a run.
    ignore(run_next_merge_check(pool, root))
    let (mr_disabled, checks_disabled, _) = @collaboration.observe_merge_checks(
      pool,
      alice,
      target_scope,
      mr.number,
    )
    assert_eq(checks_disabled.length(), 1)
    assert_true(checks_disabled[0].run_number is None)
    assert_eq(checks_disabled[0].state, "awaiting_approval")

    // Target manager alice enables 'untrusted' fork PR check policy.
    @repository.set_fork_pr_check_policy(
      pool, root, alice, target_repo, "untrusted",
    )
    assert_eq(
      @repository.fork_pr_check_policy(pool, alice, target_repo),
      "untrusted",
    )
    @collaboration.prepare_merge_checks(
      pool, target_scope, target_dir, mr_disabled,
    )
    ignore(run_next_merge_check(pool, root))
    let (mr1, checks1, _) = @collaboration.observe_merge_checks(
      pool,
      alice,
      target_scope,
      mr.number,
    )
    guard mr1.test_merge_sha is Some(cand1) else {
      fail("mr1.test_merge_sha was None")
    }
    assert_not_eq(cand1, head1)
    assert_eq(checks1.length(), 1)
    assert_true(checks1[0].run_number is Some(_))
    assert_eq(checks1[0].candidate_sha, Some(cand1))

    // Provider eligibility: a provider scoped ONLY to bob's fork MUST NOT claim target's run!
    let c = @runtime.Coordinator::new(pool)
    let fork_provider_token = "1".repeat(64)
    let target_provider_token = "2".repeat(64)
    ignore(
      c.create_provider(
        admin,
        "fork-only-provider",
        fork_provider_token,
        ["self-hosted", "linux"],
        [fork_scope.repo],
      ),
    )
    ignore(
      c.create_provider(
        admin,
        "target-provider",
        target_provider_token,
        ["self-hosted", "linux"],
        [target_repo],
      ),
    )
    let caps = [
      "scripts", "actions", "checkout", "moonbit", "oidc", "api", "dependencies",
      "secrets", "reports", "containers",
    ]
    let fork_claim = c.claim(fork_provider_token, {
      version: 1,
      assignment_version: 20,
      capabilities: caps,
      request_id: "f".repeat(32),
      attempt_token: "e".repeat(64),
      runner_os: None,
      environments: None,
    })
    assert_true(fork_claim is None)

    // Target-scoped provider claims and executes both jobs sequentially (1 active job per provider).
    let oidc_path = root + "/fork-oidc.json"
    @test_support.create_oidc_config(oidc_path, "https://issuer.example")
    let oidc = @oidc.Service::new(pool, oidc=@oidc.OidcIssuer::load(oidc_path))
    let mut saw_verify = false
    let mut saw_write_only = false
    for i in 0..<2 {
      let lease = ("a" + i.to_string()).repeat(32)
      let exec_id = ("d" + i.to_string()).repeat(16)
      let claimed_opt = c.claim(target_provider_token, {
        version: 1,
        assignment_version: 20,
        capabilities: caps,
        request_id: ("c" + i.to_string()).repeat(16),
        attempt_token: lease,
        runner_os: None,
        environments: None,
      })
      guard claimed_opt is Some(claimed) else {
        fail("target provider claim #\{i} returned None")
      }
      assert_eq(claimed.repository, "alice/demo")
      assert_eq(claimed.commit_sha, cand1)
      // Verify untrusted fork permission downgrade in runner assignment!
      assert_false(claimed.job.permissions.pull_requests_write)
      assert_false(claimed.job.permissions.checks_write)
      assert_false(claimed.job.permissions.packages_write)
      assert_false(claimed.job.permissions.id_token_write)
      assert_true(claimed.job.permissions.contents != Write)
      assert_true(claimed.job.dependencies is Denied)
      let aid = @runtime.parse_attempt_id(claimed.attempt_id)
      ignore(c.start(aid, lease, 1, execution_id=exec_id))
      let step_id = if claimed.job.id == "verify" { "test" } else { "check" }
      ignore(
        c.update_step(aid, lease, { version: 1, step_id, report: Running, }),
      )
      if claimed.job.id == "verify" {
        saw_verify = true
        assert_true(claimed.job.permissions.contents is Read)
        assert_true(claimed.job.permissions.actions_read)

        // 1) Target repository secrets MUST be denied!
        try
          ignore(
            c.step_secrets(aid, lease, {
              version: 1,
              execution_id: exec_id,
              step_id: "test",
            }),
          )
        catch {
          @domain.Forbidden(message~) =>
            assert_true(message.contains("secrets"))
          err => raise err
        } noraise {
          _ => fail("untrusted fork run accessed target repository secret")
        }

        // 2) OIDC tokens MUST be denied!
        try
          ignore(
            oidc.oidc_runtime(aid, lease, { version: 1, execution_id: exec_id, }),
          )
        catch {
          @domain.Forbidden(message~) => assert_true(message.contains("OIDC"))
          err => raise err
        } noraise {
          _ => fail("untrusted fork run acquired OIDC token")
        }

        // 3) Job API token allows read-only ops, DENIES all write ops!
        let api_token = c.api_runtime(aid, lease, {
            version: 1,
            execution_id: exec_id,
          }).token
        ignore(c.authenticate_job_api(api_token, target_repo, ContentsRead))
        ignore(c.authenticate_job_api(api_token, target_repo, ActionsRead))
        for
          write_op in (
            [
              @runtime.JobApiOperation::ContentsWrite,
              GitWrite,
              PullRequestsWrite,
              ChecksWrite,
              PackagesWrite,
            ] : Array[@runtime.JobApiOperation]) {
          try
            ignore(c.authenticate_job_api(api_token, target_repo, write_op))
          catch {
            @domain.Forbidden(message~) =>
              assert_true(message.contains("write-capable job tokens"))
            err => raise err
          } noraise {
            _ => fail("untrusted fork job token authorized write operation")
          }
        }
      } else {
        saw_write_only = true
        assert_true(claimed.job.permissions.contents is Denied)
        assert_false(claimed.job.permissions.actions_read)

        // 4) Write-only job cannot acquire ANY job API token at all!
        try
          ignore(
            c.api_runtime(aid, lease, { version: 1, execution_id: exec_id, }),
          )
        catch {
          @domain.Forbidden(message~) =>
            assert_true(message.contains("write-capable job tokens"))
          err => raise err
        } noraise {
          _ => fail("write-only fork job acquired API token")
        }
      }
      ignore(
        c.update_step(aid, lease, {
          version: 1,
          step_id,
          report: Finished(Success),
        }),
      )
      ignore(
        c.complete(aid, lease, {
          version: 1,
          conclusion: "success",
          last_log_sequence: "0",
          outputs: Map([]),
        }),
      )
    }
    assert_true(saw_verify && saw_write_only)
    let (_, checks1_done, _) = @collaboration.observe_merge_checks(
      pool,
      alice,
      target_scope,
      mr.number,
    )
    assert_eq(checks1_done[0].state, "completed")
    assert_eq(checks1_done[0].conclusion, "success")

    // 5) Updating the fork head produces a fresh candidate and fresh visible check results!
    let head2 = @test_support.merge_test_commit(
      fork_dir,
      "feature-fork",
      head1,
      "fork commit 2\n",
      preserve_files=true,
    )
    let refreshed = @collaboration.refresh_fork_merge_request(
      pool, root, target_scope, mr1,
    )
    assert_eq(refreshed.head_sha, Some(head2))
    ignore(run_next_merge_check(pool, root))
    let (mr2, checks2, _) = @collaboration.observe_merge_checks(
      pool,
      alice,
      target_scope,
      mr.number,
    )
    guard mr2.test_merge_sha is Some(cand2) else {
      fail("mr2.test_merge_sha was None")
    }
    assert_not_eq(cand2, cand1)
    assert_eq(checks2.length(), 1)
    assert_eq(checks2[0].candidate_sha, Some(cand2))
    assert_not_eq(checks2[0].run_number, checks1_done[0].run_number)
    assert_eq(checks2[0].state, "queued")
  })
}
