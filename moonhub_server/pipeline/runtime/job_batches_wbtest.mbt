///|
async test "static job batches handle forward dependencies and roll back all tables on edge failure" {
  // 100 jobs, 200 labels, 100 runner groups and 150 forward edges.
  let shards = [ for i in 1..<=75 => i.to_string() ].join(",")
  let checks = [ for i in 1..<=23 => i.to_string() ].join(",")
  let source =
    $|on: workflow_dispatch
    $|jobs:
    $|  build:
    $|    needs: [setup, plan]
    $|    runs-on: {group: trusted, labels: linux}
    $|    strategy: {matrix: {shard: [\{shards}]}}
    $|    steps: [{run: echo test}]
    $|  check:
    $|    runs-on: {group: public, labels: linux}
    $|    strategy: {matrix: {shard: [\{checks}]}}
    $|    steps: [{run: echo check}]
    $|  setup:
    $|    runs-on: {group: tools, labels: linux}
    $|    steps: [{run: echo setup}]
    $|  plan:
    $|    runs-on: {group: tools, labels: linux}
    $|    steps: [{run: echo plan}]
  let workflow = @workflow.parse(source) catch {
    @workflow.InvalidWorkflow(message) => fail(message)
  }
  let jobs = workflow.jobs
  @db_test.with_ssh_test_db(pool => {
    let run : RunId = @ids.Id::new(
      @db_test.insert_legacy_run(
        pool,
        @ids.Id::new(1L),
        1L,
        @ids.Id::new(1L),
        "refs/ci/1",
        10L,
      ),
    )
    try
      pool.with_transaction(tx => {
        @db_test.reject_multiple_job_needs(tx)
        ignore(@queries.insert_jobs(tx, run, jobs))
      })
    catch {
      err => assert_true(@database.write_failure(err) is UniqueConflict)
    } noraise {
      _ => fail("expected a failed dependency batch")
    }
    assert_eq(@db_test.job_count(pool), 0)
    assert_eq(@db_test.job_need_count(pool), 0)
    let ids = pool.with_transaction(tx => {
      assert_true(@queries.insert_jobs(tx, run, []).is_empty())
      @queries.insert_jobs(tx, run, jobs)
    })
    assert_eq(@db_test.job_need_count(pool), 150)
    let rows = @db_test.batch_jobs(pool, run)
    assert_eq(rows.length(), 100)
    for index, row in rows {
      assert_eq(row.id, ids[index])
      assert_eq(row.key, jobs[index].id)
      assert_eq(row.ordinal, index.to_int64())
      assert_eq(row.labels, ["linux", "self-hosted"])
      assert_eq(row.group_name, Some(jobs[index].runner_group))
      assert_true(row.definition_key is None)
    }
  })
}

///|
async test "maximum dynamic expansion appends ordinals, deduplicates needs and preserves child snapshots" {
  let source =
    #|on: workflow_dispatch
    #|jobs:
    #|  plan:
    #|    runs-on: self-hosted
    #|    steps: [{run: echo plan}]
    #|  build:
    #|    needs: plan
    #|    runs-on: {group: trusted, labels: linux}
    #|    strategy: {matrix: '${{ fromJSON(needs.plan.outputs.matrix) }}'}
    #|    steps: [{run: echo test}]
  let jobs = @workflow.parse(source).jobs
  let parent = jobs[1]
  let (_, children) = @workflow.expand_dynamic_matrix(
    parent,
    {},
    remaining_jobs=255,
    remaining_steps=4095,
    remaining_bytes=1040000,
    saved_matrix=Some({
      "shard": ToJson::to_json([ for index in 0..<255 => index ]),
    }),
  )
  @db_test.with_ssh_test_db(pool => {
    let run : RunId = @ids.Id::new(
      @db_test.insert_legacy_run(
        pool,
        @ids.Id::new(1L),
        1L,
        @ids.Id::new(1L),
        "refs/ci/1",
        10L,
      ),
    )
    let ids = pool.with_transaction(tx => {
      ignore(@queries.insert_jobs(tx, run, jobs))
      let inserted = @queries.insert_jobs(tx, run, children, parent~)
      @queries.save_job_definitions(tx, [(inserted[0], children[1])])
      inserted
    })
    assert_eq(ids.length(), 255)
    assert_eq(@db_test.job_need_count(pool), 511)
    let rows = @db_test.batch_jobs(pool, run)
    assert_eq(rows.length(), 257)
    for index, child in children {
      let row = rows[index + 2]
      assert_eq(row.id, ids[index])
      assert_eq(row.ordinal, index.to_int64() + 2L)
      assert_eq(row.key, child.id)
      assert_eq(row.definition_key, Some(child.id))
      assert_eq(row.group_name, Some("trusted"))
      assert_eq(row.labels, ["linux", "self-hosted"])
    }
  })
}
