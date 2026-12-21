///|
async test "deployment JSON byte limits roll back runs and reruns only use saved data" {
  @db_test.with_ssh_test_db(pool => {
    let source = "on: workflow_dispatch\njobs:\n  skip:\n    if: false\n    runs-on: self-hosted\n    steps: [{run: echo skipped}]\n"
    let actor = @domain.UserId::new(1L)
    let repo = @domain.RepositoryId::new(1L)
    let definition = @workflow.parse(source)
    pool.with_client(client => {
      let create : async (String, Run?) -> Run = (name, previous) => {
        client.with_transaction(tx => {
          let pin = "refs/moonhub/pipelines/" + name
          let request : RunSnapshotRequest = match previous {
            Some(run) => Rerun(RerunRequest::new(actor, pin, run, AllJobs))
            None =>
              Initial(Manual(Map([])), {
                repository_id: repo,
                actor_id: actor,
                workflow_path: ".github/workflows/build.yml",
                workflow_name: "Snapshot",
                branch: "main",
                sha: "a".repeat(40),
                pin,
                source,
                definition,
                repository: "alice/demo",
              })
          }
          insert_run_snapshot(tx, request, now=1000L)
        })
      }
      let saved : async (Run) -> String = run => {
        @db_test.deployment_snapshot(client, run.id)
      }
      // Six one-letter keys add 43 bytes of JSON punctuation and key names.
      let tail = 262144 - 43 - 5 * 49152
      @db_test.seed_environment(client)
      ignore(@db_test.seed_environment_variable(client, "x".repeat(tail)))
      let first = create("first", None)
      let original = saved(first)
      ignore(@db_test.extend_environment_value(client))
      try create("oversized", None) catch {
        @domain.BadRequest(message~) =>
          assert_eq(message, "Environment variable snapshot exceeds 256 KiB.")
        err => raise err
      } noraise {
        _ => fail("accepted oversized environment")
      }
      assert_eq(@db_test.run_count(client), 1)
      assert_eq(saved(create("copy", Some(first))), original)
      ignore(@db_test.delete_deployment_snapshot(client, first.id))
      assert_eq(saved(create("legacy", Some(first))), "{}")
      @db_test.reset_environment_data(client)
      let base = client.with_transaction(tx => {
        @queries.encode_deployment_snapshot(
          @queries.deployment_environments(tx, repo),
        ).byte_length()
      })
      let remaining = 1048576 - base
      for id in 1..<5 {
        let size = remaining / 4 + (if id == 4 { remaining % 4 } else { 0 })
        ignore(
          @db_test.set_environment_value(
            client,
            "x".repeat(size),
            id.to_int64(),
          ),
        )
      }
      assert_eq(@utf8.encode(saved(create("full", None))).length(), 1048576)
      ignore(@db_test.grow_environment_values(client))
      try create("overflow", None) catch {
        @domain.BadRequest(message~) =>
          assert_eq(message, "Deployment configuration snapshot exceeds 1 MiB.")
        err => raise err
      } noraise {
        _ => fail("accepted oversized configuration")
      }
      assert_eq(@db_test.run_count(client), 4)
    })
  })
}
