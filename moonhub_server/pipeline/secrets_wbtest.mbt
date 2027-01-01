///|
let secret_workflow : String =
  #|on: workflow_dispatch
  #|jobs:
  #|  build:
  #|    runs-on: [self-hosted, linux]
  #|    steps:
  #|      - id: check
  #|        env:
  #|          CREDENTIALS: ${{ secrets.publish_token }}
  #|        run: printf '%s' "$CREDENTIALS"

///|
let credentials_fixture : String = "{\"username\":\"private-user\",\"token\":\"private-token-value\"}"

///|
async fn with_secret_fixture(
  f : async (@database.Database, String, PipelineFixture, @runtime.Run) -> Unit,
  two_steps~ : Bool = false,
) -> Unit {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(
      @test_support.workflow_commit(
        protocol_repo.git_dir(root),
        if two_steps {
          secret_workflow +
          "\n      - id: later\n        env: {CREDENTIALS: '${{ secrets.PUBLISH_TOKEN }}'}\n        run: 'true'"
        } else {
          secret_workflow
        },
      ),
    )
    let metadata = @runtime.save_secret(
      pool,
      root,
      actor,
      @repository.repository_scope(pool, actor, protocol_repo),
      "publish_token",
      Some(credentials_fixture),
      "pipeline",
      ".github/workflows/build.yml",
      0L,
    )
    assert_eq(metadata.name, "PUBLISH_TOKEN")
    assert_true(metadata.version > 0L)
    let run = create_run(
      pool, root, actor, protocol_repo, "pipeline", ".github/workflows/build.yml",
    )
    let coordinator = test_services(pool)
    ignore(
      coordinator.runtime.create_provider(
        @identity.active_user_by_name(pool, "admin"),
        "secrets",
        provider_secret,
        ["self-hosted", "linux"],
        [protocol_repo],
      ),
    )
    f(pool, root, coordinator, run)
  })
}

///|
async test "repository secrets require managers validate inputs and survive deletion without stale revision reuse" {
  with_secret_fixture((pool, root, _, run) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let metadata = @runtime.list_secrets(pool, actor, protocol_repo)[0]
    assert_eq(metadata.name, "PUBLISH_TOKEN")
    assert_true(
      !Debug::to_repr(metadata).to_string().contains("private-token-value"),
    )
    let bob = @identity.active_user_by_name(pool, "bob")
    try ignore(@runtime.list_secrets(pool, bob, protocol_repo)) catch {
      @domain.NotFound(_) | @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("outsider listed secrets")
    }
    for
      name in [
        "1TOKEN", "bad-name", "GITHUB_TOKEN", "RUNNER_TOKEN", "MOONHUB_TOKEN",
      ] {
      try
        @runtime.save_secret(
          pool,
          root,
          actor,
          @repository.repository_scope(pool, actor, protocol_repo),
          name,
          Some("value"),
          "pipeline",
          ".github/workflows/build.yml",
          0L,
        )
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid secret name")
      }
    }
    for value in ["", "a\u{0000}b", "x".repeat(16385)] {
      try
        @runtime.save_secret(
          pool,
          root,
          actor,
          @repository.repository_scope(pool, actor, protocol_repo),
          "BAD",
          Some(value),
          "pipeline",
          ".github/workflows/build.yml",
          0L,
        )
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("accepted invalid secret value")
      }
    }
    try
      @runtime.save_secret(
        pool,
        root,
        actor,
        @repository.repository_scope(pool, actor, protocol_repo),
        metadata.name,
        Some("stale"),
        "pipeline",
        metadata.workflow_path,
        0L,
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale save overwrote secret")
    }
    let _ = @runtime.save_secret(
      pool,
      root,
      actor,
      @repository.repository_scope(pool, actor, protocol_repo),
      metadata.name,
      None,
      "pipeline",
      metadata.workflow_path,
      metadata.version,
    )
    let updated = @runtime.list_secrets(pool, actor, protocol_repo)[0]
    assert_true(updated.version > metadata.version)
    {
      assert_eq((@db_test.stored_secret(pool) : String), credentials_fixture)
      assert_eq(
        (@db_test.run_definition(pool, run.id) : String).contains(
          credentials_fixture,
        ),
        false,
      )
      for row in @db_test.secret_audit(pool) {
        assert_true(!(row.detail : String).contains("private"))
      }
    }
    @runtime.delete_secret(
      pool,
      actor,
      protocol_repo,
      metadata.name,
      updated.version,
    )
    let _ = @runtime.save_secret(
      pool,
      root,
      actor,
      @repository.repository_scope(pool, actor, protocol_repo),
      metadata.name,
      Some("new-value"),
      "pipeline",
      metadata.workflow_path,
      0L,
    )
    let recreated = @runtime.list_secrets(pool, actor, protocol_repo)[0]
    assert_true(recreated.version > updated.version)
    try
      @runtime.delete_secret(
        pool,
        actor,
        protocol_repo,
        metadata.name,
        updated.version,
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("stale delete removed recreated secret")
    }
  })
}

///|
async test "secret policy rejects different branches workflows and MR contexts before snapshot insertion" {
  with_secret_fixture((pool, root, _, run) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    ignore(
      @gitops.merge_git(protocol_repo.git_dir(root), [
        "update-ref",
        "refs/heads/untrusted",
        run.commit_sha,
      ]),
    )
    try
      ignore(
        create_run(
          pool,
          root,
          actor,
          protocol_repo,
          "untrusted",
          run.workflow_path,
        ),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("untrusted branch used a secret")
    }
    let repo_id = run.repository_id
    for reference in ["refs/tags/untrusted", "refs/tags/other"] {
      let event : @runtime.RunTrigger = Push(@runtime.RefEventId::new(1L), {
        reference,
        before: "0".repeat(40),
        after: run.commit_sha,
      })
      try
        pool.with_transaction(tx => {
          ignore(
            @runtime.insert_run_snapshot(
              tx,
              Initial(event, {
                repository_id: repo_id,
                actor_id: actor.id,
                workflow_path: run.workflow_path,
                workflow_name: run.workflow_name,
                branch: "pipeline",
                sha: run.commit_sha,
                pin: "refs/moonhub/pipelines/rejected",
                source: run.workflow_source,
                definition: run.definition,
                repository: "alice/demo",
              }),
            ),
          )
        })
      catch {
        @domain.BadRequest(_) => ()
        err => raise err
      } noraise {
        _ => fail("unsupported event gained secret access")
      }
    }
    let secret = @runtime.list_secrets(pool, actor, protocol_repo)[0]
    let _ = @runtime.save_secret(
      pool,
      root,
      actor,
      @repository.repository_scope(pool, actor, protocol_repo),
      secret.name,
      None,
      "pipeline",
      ".github/workflows/other.yml",
      secret.version,
    )
    try
      ignore(
        create_run(
          pool,
          root,
          actor,
          protocol_repo,
          "pipeline",
          run.workflow_path,
        ),
      )
    catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("wrong workflow used a secret")
    }
  })
}

///|
async test "step secret delivery binds execution and step masks issued values across rotation deletion and chunks" {
  with_secret_fixture((pool, root, coordinator, run) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let assignment = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    assert_eq(assignment.version, @protocol.assignment_version)
    assert_true(
      !assignment.to_json().stringify().contains("private-token-value"),
    )
    assert_eq(
      assignment.job.steps[0].kind
      .secret_bindings(assignment.job.steps[0].settings)
      .get("CREDENTIALS"),
      Some("PUBLISH_TOKEN"),
    )
    let id = @runtime.parse_attempt_id(assignment.attempt_id)
    let request : @protocol.SecretRequest = {
      version: 1,
      execution_id: "c".repeat(32),
      step_id: "check",
    }
    try
      ignore(coordinator.runtime.step_secrets(id, attempt_secret, request))
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("leased attempt fetched secrets")
    }
    ignore(
      coordinator.runtime.start(
        id,
        attempt_secret,
        1,
        execution_id=request.execution_id,
      ),
    )
    try
      ignore(coordinator.runtime.step_secrets(id, attempt_secret, request))
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("pending step fetched secrets")
    }
    ignore(
      coordinator.runtime.update_step(id, attempt_secret, {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    try
      ignore(coordinator.runtime.step_secrets(id, provider_secret, request))
    catch {
      @domain.Unauthorized(_) => ()
      err => raise err
    } noraise {
      _ => fail("provider credential fetched secrets")
    }
    try
      ignore(
        coordinator.runtime.step_secrets(id, attempt_secret, {
          ..request,
          execution_id: "d".repeat(32),
        }),
      )
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("wrong execution fetched secrets")
    }
    assert_eq(
      coordinator.runtime.step_secrets(id, attempt_secret, request).env.get(
        "CREDENTIALS",
      ),
      Some(credentials_fixture),
    )
    let secret = @runtime.list_secrets(pool, actor, protocol_repo)[0]
    let _ = @runtime.save_secret(
      pool,
      root,
      actor,
      @repository.repository_scope(pool, actor, protocol_repo),
      secret.name,
      Some("replacement-token"),
      "pipeline",
      run.workflow_path,
      secret.version,
    )
    assert_eq(
      coordinator.runtime.step_secrets(id, attempt_secret, request).env.get(
        "CREDENTIALS",
      ),
      Some(credentials_fixture),
    )
    ignore(
      coordinator.runtime.append_log(
        id,
        attempt_secret,
        log_request(1L, "credential=" + credentials_fixture[:30].to_owned()),
      ),
    )
    ignore(
      coordinator.runtime.append_log(
        id,
        attempt_secret,
        log_request(
          2L,
          credentials_fixture[30:].to_owned() + "\ntoken=private-token-",
        ),
      ),
    )
    let secret = @runtime.list_secrets(pool, actor, protocol_repo)[0]
    @runtime.delete_secret(
      pool,
      actor,
      protocol_repo,
      secret.name,
      secret.version,
    )
    ignore(
      coordinator.runtime.append_log(
        id,
        attempt_secret,
        log_request(3L, "value\ntruncated=private-tok"),
      ),
    )
    try
      ignore(coordinator.runtime.step_secrets(id, attempt_secret, request))
    catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("deleted secret was issued again")
    }
    ignore(
      coordinator.runtime.complete(
        id,
        attempt_secret,
        completion(conclusion="failure", last=3L),
      ),
    )
    let logs = coordinator.runtime.read_log_page(
        actor,
        protocol_repo,
        run.number,
        id,
      ).chunks
      .map(chunk => chunk.text)
      .join("")
    assert_eq(logs, "credential=***\ntoken=***\ntruncated=***")
    {
      assert_true(@db_test.secret_delivery_count(pool) == 0)
      for row in @db_test.log_chunks(pool) {
        assert_true(!(row.content : String).contains("private-token"))
      }
    }
    try ignore(rerun_run(pool, root, actor, protocol_repo, run.number)) catch {
      @domain.BadRequest(_) => ()
      err => raise err
    } noraise {
      _ => fail("rerun bypassed deleted secret policy")
    }
  })
}

///|
async test "rotated values apply to later steps and reruns without changing the source snapshot" {
  with_secret_fixture(
    (pool, root, coordinator, run) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let assignment = coordinator.runtime
        .claim(provider_secret, claim_request())
        .unwrap()
      let id = @runtime.parse_attempt_id(assignment.attempt_id)
      let request : @protocol.SecretRequest = {
        version: 1,
        execution_id: "c".repeat(32),
        step_id: "check",
      }
      ignore(
        coordinator.runtime.start(
          id,
          attempt_secret,
          1,
          execution_id=request.execution_id,
        ),
      )
      ignore(
        coordinator.runtime.update_step(id, attempt_secret, {
          version: 1,
          step_id: "check",
          report: Running,
        }),
      )
      assert_eq(
        coordinator.runtime.step_secrets(id, attempt_secret, request).env.get(
          "CREDENTIALS",
        ),
        Some(credentials_fixture),
      )
      let current = @runtime.list_secrets(pool, actor, protocol_repo)[0]
      let _ = @runtime.save_secret(
        pool,
        root,
        actor,
        @repository.repository_scope(pool, actor, protocol_repo),
        current.name,
        Some("next-step-value"),
        current.branch,
        current.workflow_path,
        current.version,
      )
      ignore(
        coordinator.runtime.update_step(id, attempt_secret, {
          version: 1,
          step_id: "check",
          report: Finished(Success),
        }),
      )
      ignore(
        coordinator.runtime.update_step(id, attempt_secret, {
          version: 1,
          step_id: "later",
          report: Running,
        }),
      )
      assert_eq(
        coordinator.runtime.step_secrets(id, attempt_secret, {
          ..request,
          step_id: "later",
        }).env.get("CREDENTIALS"),
        Some("next-step-value"),
      )
      ignore(
        coordinator.runtime.update_step(id, attempt_secret, {
          version: 1,
          step_id: "later",
          report: Finished(Success),
        }),
      )
      ignore(coordinator.runtime.complete(id, attempt_secret, completion()))
      let rerun = rerun_run(pool, root, actor, protocol_repo, run.number)
      assert_eq(rerun.commit_sha, run.commit_sha)
      assert_eq(rerun.workflow_source, run.workflow_source)
      let token = "d".repeat(64)
      let assigned = coordinator.runtime
        .claim(provider_secret, claim_request(id="2", secret=token))
        .unwrap()
      let next_id = @runtime.parse_attempt_id(assigned.attempt_id)
      ignore(
        coordinator.runtime.start(
          next_id,
          token,
          1,
          execution_id=request.execution_id,
        ),
      )
      ignore(
        coordinator.runtime.update_step(next_id, token, {
          version: 1,
          step_id: "check",
          report: Running,
        }),
      )
      assert_eq(
        coordinator.runtime.step_secrets(next_id, token, request).env.get(
          "CREDENTIALS",
        ),
        Some("next-step-value"),
      )
    },
    two_steps=true,
  )
}

///|
async test "repository members cannot manage secrets and revoked provider grants prevent delivery" {
  with_secret_fixture((pool, _, coordinator, _) => {
    let bob = @identity.active_user_by_name(pool, "bob")
    ignore(@db_test.grant_run_membership(pool, bob.id))
    try ignore(@runtime.list_secrets(pool, bob, protocol_repo)) catch {
      @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("ordinary repository member managed secrets")
    }
    let assigned = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let id = @runtime.parse_attempt_id(assigned.attempt_id)
    let request : @protocol.SecretRequest = {
      version: 1,
      execution_id: "c".repeat(32),
      step_id: "check",
    }
    ignore(
      coordinator.runtime.start(
        id,
        attempt_secret,
        1,
        execution_id=request.execution_id,
      ),
    )
    ignore(
      coordinator.runtime.update_step(id, attempt_secret, {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    let admin = @identity.active_user_by_name(pool, "admin")
    coordinator.runtime.set_provider_scope(
      admin,
      coordinator.runtime.list_providers(admin)[0].id,
      @runtime.ProviderScope::parse("selected"),
      [],
    )
    try
      ignore(coordinator.runtime.step_secrets(id, attempt_secret, request))
    catch {
      @runtime.Conflict(_) => ()
      err => raise err
    } noraise {
      _ => fail("revoked provider grant exposed a secret")
    }
  })
}

///|
async test "org-level shared secrets support fallback, repo override precedence, shadowing, and MR check isolation" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    assert_true(@identity.create_team(pool, alice, "acme-sec", "Acme Sec"))
    let org = @identity.get_team_by_name_key(pool, "acme-sec").unwrap()
    let org_repo : @domain.RepoId = { owner: "acme-sec", name: "app", }
    @repository.create_managed_repository(
      pool, root, org_repo, "private", false,
    )
    let workflow =
      #|on: workflow_dispatch
      #|jobs:
      #|  build:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - id: check
      #|        env:
      #|          ORG_VAR: ${{ secrets.ORG_ONLY }}
      #|          SHARED_VAR: ${{ secrets.SHARED_KEY }}
      #|        run: printf '%s:%s' "$ORG_VAR" "$SHARED_VAR"
    let sha = @test_support.workflow_commit(org_repo.git_dir(root), workflow)
    ignore(
      @gitops.merge_git(org_repo.git_dir(root), [
        "update-ref", "refs/heads/master", sha,
      ]),
    )
    // Save org-level secrets
    ignore(
      @runtime.save_team_secret(pool, alice, org, "ORG_ONLY", "from-org", 0L),
    )
    ignore(
      @runtime.save_team_secret(
        pool, alice, org, "SHARED_KEY", "from-org-shared", 0L,
      ),
    )
    ignore(
      @runtime.save_team_secret(
        pool, alice, org, "BRANCH_GUARDED", "org-fallback", 0L,
      ),
    )
    // Override SHARED_KEY at repository level on pipeline branch
    let scope = @repository.repository_scope(pool, alice, org_repo)
    ignore(
      @runtime.save_secret(
        pool,
        root,
        alice,
        scope,
        "SHARED_KEY",
        Some("from-repo-override"),
        "pipeline",
        ".github/workflows/build.yml",
        0L,
      ),
    )
    // Define a branch-restricted repo secret on master; must shadow org secret on pipeline
    ignore(
      @runtime.save_secret(
        pool,
        root,
        alice,
        scope,
        "BRANCH_GUARDED",
        Some("repo-master-only"),
        "master",
        ".github/workflows/build.yml",
        0L,
      ),
    )
    // Verify trusted dispatch delivers org fallback + repo override
    let run = create_run(
      pool, root, alice, org_repo, "pipeline", ".github/workflows/build.yml",
    )
    let coordinator = test_services(pool)
    ignore(
      coordinator.runtime.create_provider(
        admin,
        "org-secrets",
        provider_secret,
        ["self-hosted", "linux"],
        [org_repo],
      ),
    )
    let assigned = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let attempt_id = @runtime.parse_attempt_id(assigned.attempt_id)
    let request : @protocol.SecretRequest = {
      version: 1,
      execution_id: "c".repeat(32),
      step_id: "check",
    }
    ignore(
      coordinator.runtime.start(
        attempt_id,
        attempt_secret,
        1,
        execution_id=request.execution_id,
      ),
    )
    ignore(
      coordinator.runtime.update_step(attempt_id, attempt_secret, {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    let delivered = coordinator.runtime.step_secrets(
      attempt_id, attempt_secret, request,
    )
    assert_eq(delivered.env.get("ORG_VAR"), Some("from-org"))
    assert_eq(delivered.env.get("SHARED_VAR"), Some("from-repo-override"))
    // Verify repo-policy shadowing prevents org fallback on disallowed branch
    let guarded_workflow =
      #|on: workflow_dispatch
      #|jobs:
      #|  build:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - id: check
      #|        env:
      #|          GUARDED: ${{ secrets.BRANCH_GUARDED }}
      #|        run: echo "$GUARDED"
    ignore(
      @test_support.workflow_commit(org_repo.git_dir(root), guarded_workflow),
    )
    try
      ignore(
        create_run(
          pool, root, alice, org_repo, "pipeline", ".github/workflows/build.yml",
        ),
      )
    catch {
      @domain.BadRequest(_) | @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ =>
        fail("repo-restricted secret fell back to org secret on wrong branch")
    }
    // Verify untrusted pull_request, merge_group, and tag push events are strictly denied org secrets
    let pr_repo : @database.EventRepository = { full_name: "acme-sec/app", }
    for
      trigger in (
        [
          PullRequest(@runtime.WorkflowEventId::new(1L), {
            action: "opened",
            number: 1.0,
            reference: "refs/pull/1/merge",
            repository: pr_repo,
            pull_request: {
              id: 1.0,
              number: 1.0,
              title: "Untrusted PR",
              body: "",
              draft: false,
              merged: false,
              state: "open",
              head: {
                sha: run.commit_sha,
                reference: "feature",
                repo: pr_repo,
              },
              base: { sha: run.commit_sha, reference: "master", repo: pr_repo, },
            },
          }),
          MergeGroup(@runtime.MergeGroupId::new(1L), {
            action: "checks_requested",
            reference: "refs/heads/mq",
            merge_group: {
              head_sha: run.commit_sha,
              head_ref: "refs/heads/mq",
              base_sha: run.commit_sha,
              base_ref: "refs/heads/master",
            },
            repository: {
              id: run.repository_id.0.to_string(),
              full_name: "acme-sec/app",
            },
            sender: {
              login: "alice",
              username: "alice",
              id: alice.id.0.to_string(),
            },
            schema_version: Some(1),
            event: Some("merge_group"),
            occurred_at: None,
          }),
          Push(@runtime.RefEventId::new(1L), {
            reference: "refs/tags/untrusted",
            before: "0".repeat(40),
            after: run.commit_sha,
          }),
        ] : Array[@runtime.RunTrigger]) {
      try
        pool.with_transaction(tx => {
          ignore(
            @runtime.insert_run_snapshot(
              tx,
              Initial(trigger, {
                repository_id: run.repository_id,
                actor_id: alice.id,
                workflow_path: run.workflow_path,
                workflow_name: run.workflow_name,
                branch: "pipeline",
                sha: run.commit_sha,
                pin: "refs/moonhub/pipelines/org-rejected",
                source: run.workflow_source,
                definition: run.definition,
                repository: "acme-sec/app",
              }),
            ),
          )
        })
      catch {
        @domain.BadRequest(_) | @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("untrusted trigger accessed org-level secret")
      }
    }
  })
}

///|
async test "organization secret visibility whitelist, branch, and workflow policies enforce runtime injection" {
  @test_support.with_repository_test_data((pool, root) => {
    let alice = @identity.active_user_by_name(pool, "alice")
    let admin = @identity.active_user_by_name(pool, "admin")
    assert_true(
      @identity.create_team(pool, alice, "acme-pol", "Acme Secret Policy"),
    )
    let org = @identity.get_team_by_name_key(pool, "acme-pol").unwrap()
    let allowed_repo : @domain.RepoId = { owner: "acme-pol", name: "allowed", }
    let blocked_repo : @domain.RepoId = { owner: "acme-pol", name: "blocked", }
    @repository.create_managed_repository(
      pool, root, allowed_repo, "private", false,
    )
    @repository.create_managed_repository(
      pool, root, blocked_repo, "private", false,
    )
    let workflow =
      #|on: workflow_dispatch
      #|jobs:
      #|  build:
      #|    runs-on: [self-hosted, linux]
      #|    steps:
      #|      - id: check
      #|        env:
      #|          SEL_VAR: ${{ secrets.SCOPED_ORG_SECRET }}
      #|        run: echo "$SEL_VAR"
    for r in [allowed_repo, blocked_repo] {
      let sha = @test_support.workflow_commit(r.git_dir(root), workflow)
      ignore(
        @gitops.merge_git(r.git_dir(root), [
          "update-ref", "refs/heads/master", sha,
        ]),
      )
    }
    // Create selected-repo, branch- and workflow-scoped org secret
    let saved = @runtime.save_org_secret(
      pool,
      alice,
      org,
      "SCOPED_ORG_SECRET",
      Some("scoped-secret-value"),
      0L,
      visibility="selected",
      repositories=["allowed"],
      branch="pipeline",
      workflow_path=".github/workflows/build.yml",
    )
    assert_eq(saved.visibility, "selected")
    assert_eq(saved.repositories, ["allowed"])
    assert_eq(saved.branch, "pipeline")
    assert_eq(saved.workflow_path, ".github/workflows/build.yml")
    // Newly created repository must NOT automatically enter the selected whitelist
    let newer_repo : @domain.RepoId = { owner: "acme-pol", name: "newer", }
    @repository.create_managed_repository(
      pool, root, newer_repo, "private", false,
    )
    ignore(@test_support.workflow_commit(newer_repo.git_dir(root), workflow))
    // Blocked repo and newer repo are rejected on matching branch/workflow
    for denied in [blocked_repo, newer_repo] {
      try
        ignore(
          create_run(
            pool, root, alice, denied, "pipeline", ".github/workflows/build.yml",
          ),
        )
      catch {
        @domain.BadRequest(_) | @domain.Forbidden(_) => ()
        err => raise err
      } noraise {
        _ => fail("unlisted repo \{denied.name} accessed selected org secret")
      }
    }
    // Allowed repo on wrong branch ("master" != "pipeline") is rejected
    try
      ignore(
        create_run(
          pool, root, alice, allowed_repo, "master", ".github/workflows/build.yml",
        ),
      )
    catch {
      @domain.BadRequest(_) | @domain.Forbidden(_) => ()
      err => raise err
    } noraise {
      _ => fail("wrong branch accessed branch-restricted org secret")
    }
    // Allowed repo on matching branch & workflow succeeds and injects exact value
    let _run = create_run(
      pool, root, alice, allowed_repo, "pipeline", ".github/workflows/build.yml",
    )
    let coordinator = test_services(pool)
    ignore(
      coordinator.runtime.create_provider(
        admin,
        "org-pol-runner",
        provider_secret,
        ["self-hosted", "linux"],
        [allowed_repo],
      ),
    )
    let assigned = coordinator.runtime
      .claim(provider_secret, claim_request())
      .unwrap()
    let attempt_id = @runtime.parse_attempt_id(assigned.attempt_id)
    let request : @protocol.SecretRequest = {
      version: 1,
      execution_id: "d".repeat(32),
      step_id: "check",
    }
    ignore(
      coordinator.runtime.start(
        attempt_id,
        attempt_secret,
        1,
        execution_id=request.execution_id,
      ),
    )
    ignore(
      coordinator.runtime.update_step(attempt_id, attempt_secret, {
        version: 1,
        step_id: "check",
        report: Running,
      }),
    )
    let delivered = coordinator.runtime.step_secrets(
      attempt_id, attempt_secret, request,
    )
    assert_eq(delivered.env.get("SEL_VAR"), Some("scoped-secret-value"))
    // Metadata-only policy update (value=None) preserves secret value and expands whitelist
    let updated = @runtime.save_org_secret(
      pool,
      alice,
      org,
      "SCOPED_ORG_SECRET",
      None,
      saved.version,
      visibility="selected",
      repositories=["allowed", "newer"],
      branch="pipeline",
      workflow_path=".github/workflows/build.yml",
    )
    assert_eq(updated.repositories, ["allowed", "newer"])
    // Now newer_repo can run cleanly
    ignore(
      create_run(
        pool, root, alice, newer_repo, "pipeline", ".github/workflows/build.yml",
      ),
    )
  })
}
