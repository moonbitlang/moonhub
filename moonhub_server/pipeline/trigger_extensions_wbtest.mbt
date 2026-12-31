///|
async test "tag pushes peel annotated tags preserve event refs and isolate cache scope" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo = protocol_repo
    let dir = repo.git_dir(root)
    let source = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on: {push: {tags: ['v*', '!v*-beta*'], paths: ['never/**']}}",
    )
    let sha = @test_support.workflow_commit(dir, source)
    @repository.set_pipeline_push_enabled(pool, root, actor, repo, true)
    for (name, key) in [("v1", "a"), ("v1-beta1", "b")] {
      ignore(
        @gitops.merge_git(dir, ["tag", "-a", name, sha, "-m", "tag fixture"]),
      )
      let tag = @gitops.merge_git(dir, ["rev-parse", "refs/tags/" + name])
        .trim()
        .to_owned()
      let update = "0".repeat(40) + " " + tag + " refs/tags/" + name
      @repository.record_received_transaction(
        pool,
        actor,
        repo,
        key.repeat(32),
        "prepared",
        update,
      )
      @repository.record_received_transaction(
        pool,
        actor,
        repo,
        key.repeat(32),
        "committed",
        update,
      )
      assert_true(run_next_ref_event(pool, root))
    }
    let runs = @runtime.list_runs(pool, actor, repo)
    assert_eq(runs.length(), 1)
    assert_eq(runs[0].commit_sha, sha)
    assert_eq(runs[0].context.unwrap().event_name, "push")
    assert_eq(
      runs[0].context.unwrap().event.unwrap().get("ref"),
      Some(Json::string("refs/tags/v1")),
    )
    assert_eq(
      (@db_test.cache_scope(pool, runs[0].id) : String),
      "v10:refs/tags/v1",
    )
    let c = merge_check_provider(pool)
    let (a, _) = claim_dag_attempt(c, provider_secret)
    assert_eq(a.job.context.reference, Some("refs/tags/v1"))
  })
}

///|
async test "workflow completion events deduplicate persist upstream context and bound chains" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo = protocol_repo
    ignore(@db_test.restore_default_branch(pool))
    let dir = repo.git_dir(root)
    let source = @test_support.single_job_workflow.replace_all(
      old="name: Protocol fixture",
      new="name: Upstream",
    )
    let watch = @test_support.single_job_workflow
      .replace_all(old="name: Protocol fixture", new="name: Watch")
      .replace_all(
        old="on: workflow_dispatch",
        new="on: {workflow_run: {workflows: [Upstream, Watch], types: [completed], branches: [master]}}",
      )
    let parent = @gitops.branch_sha(dir, "master")
    let sha = merge_check_commit(dir, "master", parent, "events", workflows=[
      ("build.yml", source),
      ("watch.yml", watch),
    ])
    let run = create_run(
      pool, root, actor, repo, "master", ".github/workflows/build.yml",
    )
    let c = merge_check_provider(pool)
    c.runtime.cancel_run(actor, repo, run.number)
    c.runtime.cancel_run(actor, repo, run.number)
    assert_true(run_next_workflow_event(pool, root))
    let downstream = @runtime.list_runs(pool, actor, repo)[0]
    assert_eq(downstream.workflow_name, "Watch")
    assert_true(
      downstream.context.unwrap().event.unwrap().get("workflow_run")
      is Some(
        {
          "id": Number(id, ..),
          "run_attempt": 1,
          "conclusion": "cancelled",
          "head_branch": "master",
          "head_sha": String(head),
          ..
        },
      ) &&
      id == run.public_id.0.to_double() &&
      head == sha,
    )
    // Retrying after snapshot publication cannot duplicate the run.
    ignore(@db_test.reset_workflow_events(pool))
    assert_true(run_next_workflow_event(pool, root))
    assert_eq(@runtime.list_runs(pool, actor, repo).length(), 2)
    for _ in 0..<3 {
      let latest = @runtime.list_runs(pool, actor, repo)[0]
      c.runtime.cancel_run(actor, repo, latest.number)
      ignore(run_next_workflow_event(pool, root))
    }
    assert_eq(@runtime.list_runs(pool, actor, repo).length(), 4)
    assert_false(run_next_workflow_event(pool, root))
  })
}

///|
async test "PR ready edited and closed lifecycle runs stay outside merge gates" {
  let source = "permissions: {contents: read, id-token: write}\n" +
    @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on: {pull_request: {types: [ready_for_review, edited, closed]}}",
    )
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        mr,
        Draft(scope.repo.git_dir(root)),
      )
      let draft = @collaboration.require_merge_request(pool, scope, mr.number)
      ignore(
        @collaboration.activate_merge_request(
          pool,
          scope,
          scope.repo.git_dir(root),
          actor,
          draft,
          draft.edit_version,
          MarkReady,
        ),
      )
      assert_true(run_next_workflow_event(pool, root))
      let ready = @collaboration.require_merge_request(pool, scope, mr.number)
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        ready,
        Edit("Edited title", "Body"),
      )
      assert_true(run_next_workflow_event(pool, root))
      let edited = @collaboration.require_merge_request(pool, scope, mr.number)
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        edited,
        Close(scope.repo.git_dir(root)),
      )
      assert_true(run_next_workflow_event(pool, root))
      assert_false(run_next_workflow_event(pool, root))
      let runs = @runtime.list_runs(pool, actor, protocol_repo)
      assert_eq(runs.length(), 3)
      assert_eq(runs.map(r => r.context.unwrap().event.unwrap()["action"]), [
        Json::string("closed"),
        Json::string("edited"),
        Json::string("ready_for_review"),
      ])
      assert_true(
        @collaboration.merge_checks(
          pool,
          @collaboration.require_merge_request(pool, scope, mr.number),
        ).is_empty(),
      )
      let c = merge_check_provider(pool)
      let oidc_path = root + "/oidc.json"
      @test_support.create_oidc_config(oidc_path, "https://issuer.example")
      let issuer = @oidc.OidcIssuer::load(oidc_path)
      let oidc = @oidc.Service::new(pool, oidc=issuer, clock=c.clock)
      for action in ["ready_for_review", "edited", "closed"] {
        let (a, token) = claim_dag_attempt(c, provider_secret)
        assert_eq(a.job.event.get("action"), Some(Json::string(action)))
        let id = @runtime.parse_attempt_id(a.attempt_id)
        let execution_id = "1".repeat(32)
        ignore(c.runtime.start(id, token, 1, execution_id~))
        let grant = oidc.oidc_runtime(id, token, { version: 1, execution_id, })
        let jwt = oidc.oidc_token(id, grant.token, "")
        assert_true(jwt is { "value": String(_), .. })
        ignore(complete_output_job(c, a, token, Map([])))
      }
    },
    workflow=source,
    required=false,
  )
}

///|
async test "a tag sharing a branch name cannot borrow that branch's secrets" {
  @test_support.with_repository_test_data((pool, root) => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo = protocol_repo
    let dir = repo.git_dir(root)
    let source = @test_support.single_job_workflow
      .replace_all(old="on: workflow_dispatch", new="on: push")
      .replace_all(
        old="run: echo fixture",
        new="env: {TOKEN: '${{ secrets.TOKEN }}'}\n        run: 'true'",
      )
    let sha = @test_support.workflow_commit(dir, source)
    let _ = @runtime.save_secret(
      pool,
      root,
      actor,
      @repository.repository_scope(pool, actor, repo),
      "TOKEN",
      Some("branch-only"),
      "pipeline",
      ".github/workflows/build.yml",
      0L,
    )
    @repository.set_pipeline_push_enabled(pool, root, actor, repo, true)
    let update = "0".repeat(40) + " " + sha + " refs/tags/pipeline"
    @repository.record_received_transaction(
      pool,
      actor,
      repo,
      "a".repeat(32),
      "prepared",
      update,
    )
    ignore(@gitops.merge_git(dir, ["update-ref", "refs/tags/pipeline", sha]))
    @repository.record_received_transaction(
      pool,
      actor,
      repo,
      "a".repeat(32),
      "committed",
      update,
    )
    assert_true(run_next_ref_event(pool, root))
    assert_true(@runtime.list_runs(pool, actor, repo).is_empty())
    assert_true(
      @runtime.list_trigger_events(pool, actor, repo)[0].error.contains(
        "tag pushes",
      ),
    )
  })
}

///|
async test "merged PR emits an independent closed workflow at the merge commit" {
  let source = @test_support.single_job_workflow.replace_all(
    old="on: workflow_dispatch",
    new="on: {pull_request: {types: [closed]}}",
  )
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      poll_merge_checks(pool, root)
      let c = merge_check_provider(pool)
      finish_merge_check(c)
      @collaboration.enqueue_merge(
        pool,
        scope,
        protocol_repo.git_dir(root),
        actor,
        mr.number,
        observed_merge(mr),
      )
      assert_true(@collaboration.run_next_merge_job(pool, root))
      let merged = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_eq(merged.status, "merged")
      for _ in 0..<5 {
        if !run_next_workflow_event(pool, root) {
          break
        }
      }
      let runs = @runtime.list_runs(pool, actor, protocol_repo)
      assert_eq(runs.length(), 2)
      assert_eq(runs[0].commit_sha, merged.merged_sha)
      assert_true(
        runs[0].context.unwrap().event.unwrap().get("pull_request")
        is Some({ "merged": true, "state": "closed", .. }),
      )
      let (a, _) = claim_dag_attempt(c, provider_secret)
      assert_eq(a.commit_sha, merged.merged_sha)
      assert_eq(a.job.event.get("action"), Some(Json::string("closed")))
    },
    workflow=source,
  )
}

///|
async test "PR lifecycle subscriptions apply captured revision path filters" {
  for
    (filters, expected) in [
      ("paths: ['unrelated/**']", 0),
      ("paths-ignore: ['README.md']", 0),
      ("paths: ['README.md']", 1),
    ] {
    let source = @test_support.single_job_workflow.replace_all(
      old="on: workflow_dispatch",
      new="on: {pull_request: {types: [edited], " + filters + "}}",
    )
    with_merge_check_fixture(
      (pool, root, scope, actor, mr) => {
        @collaboration.edit_merge_request(
          pool,
          scope,
          actor,
          mr,
          Edit("Edited title", "Body"),
        )
        assert_true(run_next_workflow_event(pool, root))
        assert_eq(
          @runtime.list_runs(pool, actor, protocol_repo).length(),
          expected,
        )
      },
      workflow=source,
      required=false,
    )
  }
}

///|
async test "PR lifecycle path filters use captured merge bases after refs move" {
  for (pattern, expected) in [("tools_sdk/**", 0), ("README.md", 1)] {
    @test_support.with_repository_test_data((pool, root) => {
      let actor = @identity.active_user_by_name(pool, "alice")
      let scope = @repository.repository_scope(pool, actor, protocol_repo)
      let dir = protocol_repo.git_dir(root)
      let source = @test_support.single_job_workflow.replace_all(
        old="on: workflow_dispatch",
        new="on: {pull_request: {types: [edited], paths: ['" + pattern + "']}}",
      )
      let base = filter_test_commit(dir, "", "master", [
        (".github/workflows/build.yml", source),
        ("tools_sdk/main.mbt", "base"),
        ("README.md", "base"),
      ])
      let head = filter_test_commit(dir, base, "feature", [
        (".github/workflows/build.yml", source),
        ("tools_sdk/main.mbt", "base"),
        ("README.md", "feature"),
      ])
      let target = filter_test_commit(dir, base, "master", [
        (".github/workflows/build.yml", source),
        ("tools_sdk/main.mbt", "target-only"),
        ("README.md", "base"),
      ])
      let mr = @collaboration.create_merge_request(
        pool, scope, dir, actor, "filter", "", "feature", "master", false,
      )
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        mr,
        Edit("Edited title", "Body"),
      )
      // These post-event refs reverse which paths would match. Admission must
      // use the captured head/base SHAs and exclude target-only edits.
      ignore(
        filter_test_commit(dir, head, "feature", [
          (".github/workflows/build.yml", source),
          ("tools_sdk/main.mbt", "later-source"),
          ("README.md", "base"),
        ]),
      )
      ignore(
        filter_test_commit(dir, target, "master", [
          (".github/workflows/build.yml", source),
          ("tools_sdk/main.mbt", "later-target"),
          ("README.md", "base"),
        ]),
      )
      assert_true(run_next_workflow_event(pool, root))
      let runs = @runtime.list_runs(pool, actor, protocol_repo)
      assert_eq(runs.length(), expected, msg=pattern)
      if expected == 1 {
        assert_eq(runs[0].commit_sha, head)
      }
    })
  }
}

///|
async test "unknown workflow events finish with a diagnostic and do not retry" {
  @test_support.with_repository_test_data((pool, root) => {
    // Only this disposable fixture accepts event names from a newer producer.
    @db_test.revert_workflow_event_schema(pool)
    assert_true(run_next_workflow_event(pool, root))
    {
      let row = @db_test.workflow_event_state(pool)
      assert_eq((row.state : String), "processed")
      assert_eq((row.last_error : String), "unknown workflow event")
    }
    assert_false(run_next_workflow_event(pool, root))
  })
}

///|
async test "run_next_workflow_event defers when write lock is busy and scans workflows once free" {
  let source = @test_support.single_job_workflow.replace_all(
    old="on: workflow_dispatch",
    new="on: {pull_request: {types: [edited]}}",
  )
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        mr,
        Edit("Lock test", "Body"),
      )
      {
        let lock = @repository.repository_write_lock(root, protocol_repo)
        defer lock.close()
        @async.with_timeout(500, () => {
          assert_true(run_next_workflow_event(pool, root))
        })
      }
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 0)
      ignore(@db_test.reset_workflow_events(pool))
      assert_true(run_next_workflow_event(pool, root))
      assert_eq(@runtime.list_runs(pool, actor, protocol_repo).length(), 1)
    },
    workflow=source,
  )
}

///|
async test "failed Git publication rolls back Ready activity and workflow event" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = scope.repo.git_dir(root)
      @collaboration.edit_merge_request(pool, scope, actor, mr, Draft(dir))
      let draft = @collaboration.require_merge_request(pool, scope, mr.number)
      ignore(
        merge_check_commit(dir, "feature", draft.head_sha.unwrap(), "changed\n"),
      )
      // Git verifies the source ref after the transaction has inserted the activity.
      @fs.write_text(dir + "/refs/heads/feature.lock", "")
      try {
        ignore(
          @collaboration.activate_merge_request(
            pool,
            scope,
            dir,
            actor,
            draft,
            draft.edit_version,
            MarkReady,
          ),
        )
        fail("published a locked branch")
      } catch {
        @gitops.InternalFailure(details~) =>
          assert_true(details.contains("refs/heads/feature"))
        err => raise err
      }
      let current = @collaboration.require_merge_request(pool, scope, mr.number)
      assert_true(current.draft)
      assert_eq(current.edit_version, draft.edit_version)
      assert_eq(current.check_generation, draft.check_generation)
      assert_eq(current.range_activity_id, draft.range_activity_id)
      assert_eq(current.head_sha, draft.head_sha)
      assert_eq(
        @collaboration.list_merge_activity(pool, current, 1L).map(a => a.kind),
        ["draft", "opened"],
      )
      assert_false(run_next_workflow_event(pool, root))
    },
    required=false,
  )
}

///|
async test "finished workflow events clean up temporary refs/moonhub/workflow-events pins" {
  with_merge_check_fixture(
    (pool, root, scope, actor, mr) => {
      let dir = scope.repo.git_dir(root)
      @collaboration.edit_merge_request(
        pool,
        scope,
        actor,
        mr,
        Edit("Cleanup pin test", "Body"),
      )
      assert_true(run_next_workflow_event(pool, root))
      assert_eq(
        @gitops.merge_git(dir, ["for-each-ref", "refs/moonhub/workflow-events/"])
        .trim()
        .to_owned(),
        "",
      )
    },
    required=false,
  )
}
