///|
async test "display loader uses four data queries for one and 256 jobs" {
  @test_support.with_ssh_test_db(pool => {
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
            1L,
            1L,
            ".github/workflows/build.yml",
            "Budget",
            "main",
            "a".repeat(40),
            "refs/moonhub/pipelines/budget" + count.to_string(),
            source,
            definition,
            now=1000L,
          )
        })
      })
      let calls = Ref(0)
      let (_, jobs, steps, edges) = pool.with_client(client => {
        client.with_read_snapshot(snapshot => {
          load_display_rows(
            (sql, params) => {
              calls.val += 1
              snapshot.query_all(sql, params~)
            },
            run.repository_id,
            run.number,
          )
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
  @test_support.with_ssh_test_db(pool => {
    let source = "on: workflow_dispatch\njobs:\n  skip:\n    if: false\n    runs-on: self-hosted\n    steps: [{run: echo skipped}]\n"
    pool.with_client(client => {
      client.with_transaction(tx => {
        let run = insert_run_snapshot(
          tx,
          1L,
          1L,
          ".github/workflows/build.yml",
          "Skip",
          "main",
          "a".repeat(40),
          "refs/moonhub/pipelines/skip",
          source,
          @workflow.parse(source),
          now=1234L,
        )
        assert_true(run.state is Completed)
        assert_eq(
          (
            tx
            .query_one("SELECT finished_at_ms FROM pipeline_run WHERE id=?", params=[
              run.id,
            ])
            .get_name("finished_at_ms") : Int64?),
          Some(1234L),
        )
      })
    })
    let source = "on: workflow_dispatch\nconcurrency:\n  group: shared\n  cancel-in-progress: true\njobs:\n  build:\n    runs-on: self-hosted\n    steps: [{run: echo build}]\n"
    pool.with_client(client => {
      client.with_transaction(tx => {
        let definition = @workflow.parse(source)
        let prior = insert_run_snapshot(
          tx,
          1L,
          1L,
          ".github/workflows/build.yml",
          "Cancel",
          "main",
          "a".repeat(40),
          "refs/moonhub/pipelines/prior",
          source,
          definition,
          now=2000L,
        )
        ignore(
          insert_run_snapshot(
            tx,
            1L,
            1L,
            ".github/workflows/build.yml",
            "Cancel",
            "main",
            "a".repeat(40),
            "refs/moonhub/pipelines/new",
            source,
            definition,
            now=3602000L,
          ),
        )
        assert_eq(
          (
            tx
            .query_one("SELECT finished_at_ms FROM pipeline_run WHERE id=?", params=[
              prior.id,
            ])
            .get_name("finished_at_ms") : Int64?),
          Some(3602000L),
        )
        cancel_run_in_transaction(tx, prior.id, now=Some(4000000L))
        assert_eq(
          (
            tx
            .query_one("SELECT finished_at_ms FROM pipeline_run WHERE id=?", params=[
              prior.id,
            ])
            .get_name("finished_at_ms") : Int64?),
          Some(3602000L),
        )
      })
    })
  })
}

///|
async test "run timing upgrade retains legacy NULLs and finishes active runs after repeated initialization" {
  @test_support.with_ssh_test_db(pool => {
    let source = @test_support.single_job_workflow
    let (legacy, active) = pool.with_client(client => {
      client.with_transaction(tx => {
        let definition = @workflow.parse(source)
        let legacy = insert_run_snapshot(
          tx,
          1L,
          1L,
          ".github/workflows/build.yml",
          "Legacy",
          "main",
          "a".repeat(40),
          "refs/moonhub/pipelines/legacy",
          source,
          definition,
          now=1000L,
        )
        cancel_run_in_transaction(tx, legacy.id, now=Some(2000L))
        let active = insert_run_snapshot(
          tx,
          1L,
          1L,
          ".github/workflows/build.yml",
          "Active",
          "main",
          "a".repeat(40),
          "refs/moonhub/pipelines/active",
          source,
          definition,
          now=1000L,
        )
        (legacy, active)
      })
    })
    pool.with_client(client => {
      @test_support.revert_mirror_branch_schema(client)
      client.batch_execute(
        "ALTER TABLE pipeline_run DROP COLUMN finished_at_ms",
      )
      if @test_support.postgres_test_configured() {
        ignore(client.execute("UPDATE moonhub_schema SET version=70"))
      } else {
        ignore(client.execute("PRAGMA user_version=70"))
      }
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
