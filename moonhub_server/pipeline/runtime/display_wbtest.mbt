///|
async test "display loader uses four data queries for one and 256 jobs" {
  @db_test.with_ssh_test_db(pool => {
    for count in [1, 256] {
      let values = [ for index in 0..<count => index.to_string() ].join(",")
      let source = "on: workflow_dispatch\njobs:\n  build:\n    runs-on: self-hosted\n    strategy:\n      matrix:\n        shard: [" +
        values +
        "]\n    steps: [{run: echo test}]\n"
      let definition = @workflow.parse(source) catch {
        @workflow.InvalidWorkflow(message) => fail(message)
      }
      let run = pool.with_client(client => {
        client.with_transaction(tx => {
          insert_run_snapshot(
            tx,
            Initial(Manual(Map([])), {
              repository_id: @domain.RepositoryId::new(1L),
              actor_id: @domain.UserId::new(1L),
              workflow_path: ".github/workflows/build.yml",
              workflow_name: "Budget",
              branch: "main",
              sha: "a".repeat(40),
              pin: "refs/moonhub/pipelines/budget" + count.to_string(),
              source,
              definition,
              repository: "alice/demo",
            }),
            now=1000L,
          )
        })
      })
      let calls = Ref(0)
      let (_, jobs, steps, edges) = pool.with_client(client => {
        client.with_read_snapshot(snapshot => {
          @queries.load_display_rows(
            snapshot,
            run.repository_id,
            run.number,
            calls~,
          ).unwrap()
        })
      })
      assert_eq(calls.val, 4)
      assert_eq(jobs.length(), count)
      assert_true(steps.is_empty())
      assert_true(edges.is_empty())
      let display = Coordinator::new(pool).read_display(
        @identity.active_user_by_name(pool, "alice"),
        { owner: "alice", name: "demo", },
        run.number,
      )
      assert_eq(display.jobs.length(), count)
    }
  })
}

///|
async test "snapshot creation records immediate completion and concurrency cancellation with supplied time" {
  @db_test.with_ssh_test_db(pool => {
    let source = "on: workflow_dispatch\njobs:\n  skip:\n    if: false\n    runs-on: self-hosted\n    steps: [{run: echo skipped}]\n"
    pool.with_client(client => {
      client.with_transaction(tx => {
        let run = insert_run_snapshot(
          tx,
          Initial(Manual(Map([])), {
            repository_id: @domain.RepositoryId::new(1L),
            actor_id: @domain.UserId::new(1L),
            workflow_path: ".github/workflows/build.yml",
            workflow_name: "Skip",
            branch: "main",
            sha: "a".repeat(40),
            pin: "refs/moonhub/pipelines/skip",
            source,
            definition: @workflow.parse(source),
            repository: "alice/demo",
          }),
          now=1234L,
        )
        assert_true(run.state is Completed(_))
        assert_eq((@db_test.run_finish_time(tx, run.id) : Int64?), Some(1234L))
      })
    })
    let source = "on: workflow_dispatch\nconcurrency:\n  group: shared\n  cancel-in-progress: true\njobs:\n  build:\n    runs-on: self-hosted\n    steps: [{run: echo build}]\n"
    pool.with_client(client => {
      client.with_transaction(tx => {
        let definition = @workflow.parse(source)
        let prior = insert_run_snapshot(
          tx,
          Initial(Manual(Map([])), {
            repository_id: @domain.RepositoryId::new(1L),
            actor_id: @domain.UserId::new(1L),
            workflow_path: ".github/workflows/build.yml",
            workflow_name: "Cancel",
            branch: "main",
            sha: "a".repeat(40),
            pin: "refs/moonhub/pipelines/prior",
            source,
            definition,
            repository: "alice/demo",
          }),
          now=2000L,
        )
        ignore(
          insert_run_snapshot(
            tx,
            Initial(Manual(Map([])), {
              repository_id: @domain.RepositoryId::new(1L),
              actor_id: @domain.UserId::new(1L),
              workflow_path: ".github/workflows/build.yml",
              workflow_name: "Cancel",
              branch: "main",
              sha: "a".repeat(40),
              pin: "refs/moonhub/pipelines/new",
              source,
              definition,
              repository: "alice/demo",
            }),
            now=3602000L,
          ),
        )
        assert_eq(
          (@db_test.run_finish_time(tx, prior.id) : Int64?),
          Some(3602000L),
        )
        cancel_run_in_transaction(tx, prior.id, now=Some(4000000L))
        assert_eq(
          (@db_test.run_finish_time(tx, prior.id) : Int64?),
          Some(3602000L),
        )
      })
    })
  })
}

///|
async test "run timing upgrade retains legacy NULLs and finishes active runs after repeated initialization" {
  @db_test.with_ssh_test_db(fresh=true, pool => {
    let source = @test_support.single_job_workflow
    let (legacy, active) = pool.with_client(client => {
      client.with_transaction(tx => {
        let definition = @workflow.parse(source)
        let legacy = insert_run_snapshot(
          tx,
          Initial(Manual(Map([])), {
            repository_id: @domain.RepositoryId::new(1L),
            actor_id: @domain.UserId::new(1L),
            workflow_path: ".github/workflows/build.yml",
            workflow_name: "Legacy",
            branch: "main",
            sha: "a".repeat(40),
            pin: "refs/moonhub/pipelines/legacy",
            source,
            definition,
            repository: "alice/demo",
          }),
          now=1000L,
        )
        cancel_run_in_transaction(tx, legacy.id, now=Some(2000L))
        let active = insert_run_snapshot(
          tx,
          Initial(Manual(Map([])), {
            repository_id: @domain.RepositoryId::new(1L),
            actor_id: @domain.UserId::new(1L),
            workflow_path: ".github/workflows/build.yml",
            workflow_name: "Active",
            branch: "main",
            sha: "a".repeat(40),
            pin: "refs/moonhub/pipelines/active",
            source,
            definition,
            repository: "alice/demo",
          }),
          now=1000L,
        )
        (legacy, active)
      })
    })
    pool.with_client(client => {
      @db_test.revert_mirror_branch_schema(client)
      @db_test.revert_run_finish_schema(client)
      ignore(@db_test.set_schema_70(client))
    })
    @database.initialize_db(pool)
    @database.initialize_db(pool)
    let actor = @identity.active_user_by_name(pool, "alice")
    let coordinator = Coordinator::new(pool, clock=() => 3602000L)
    assert_eq(
      coordinator.read_display(
        actor,
        { owner: "alice", name: "demo", },
        legacy.number,
      ).finished_at_ms,
      None,
    )
    coordinator.cancel_run(
      actor,
      { owner: "alice", name: "demo", },
      active.number,
    )
    assert_eq(
      coordinator.read_display(
        actor,
        { owner: "alice", name: "demo", },
        active.number,
      ).finished_at_ms,
      Some(3602000L),
    )
    coordinator.cancel_run(
      actor,
      { owner: "alice", name: "demo", },
      legacy.number,
    )
    assert_eq(
      coordinator.read_display(
        actor,
        { owner: "alice", name: "demo", },
        legacy.number,
      ).finished_at_ms,
      None,
    )
  })
}

///|
async test "commit workflows select the newest branch runs and exclude merge checks" {
  @db_test.with_ssh_test_db(pool => {
    let actor = @identity.active_user_by_name(pool, "alice")
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let sha = "a".repeat(40)
    pool.with_client(client => @db_test.seed_display_runs(client, sha))
    assert_eq(
      commit_workflow_runs(pool, actor, repo, sha~).map(run => run.number),
      [4L, 3L],
    )
    assert_eq(
      commit_workflow_runs(pool, actor, repo, sha~, branch="main").map(run => {
        run.number
      }),
      [4L, 2L],
    )
    assert_true(
      commit_workflow_runs(pool, actor, repo, sha="missing").is_empty(),
    )
  })
}
