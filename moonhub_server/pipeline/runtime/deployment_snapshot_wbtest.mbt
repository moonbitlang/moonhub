///|
async test "deployment JSON byte limits roll back runs and reruns only use saved data" {
  @test_support.with_ssh_test_db(pool => {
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
        client
        .query_one(
          "SELECT data_json FROM pipeline_run_deployment_snapshot WHERE run_id=?",
          params=[run.id],
        )
        .get_name("data_json")
      }
      // Six one-letter keys add 43 bytes of JSON punctuation and key names.
      let tail = 262144 - 43 - 5 * 49152
      client.batch_execute(
        (
          #|INSERT INTO repository_deployment_environment(id,repository_id,name,reviewers_json)
          #|VALUES(1,1,'one','[]');
          #|INSERT INTO deployment_environment_variable(environment_id,name,value)
          #|SELECT 1,k,repeat('界',16384) FROM unnest(ARRAY['A','B','C','D','E']) AS k;
        ),
      )
      ignore(
        client.execute(
          "INSERT INTO deployment_environment_variable(environment_id,name,value) VALUES(1,'F',?)",
          params=["x".repeat(tail)],
        ),
      )
      let first = create("first", None)
      let original = saved(first)
      ignore(
        client.execute(
          "UPDATE deployment_environment_variable SET value=value||'x' WHERE name='F'",
        ),
      )
      try create("oversized", None) catch {
        @domain.BadRequest(message~) =>
          assert_eq(message, "Environment variable snapshot exceeds 256 KiB.")
        err => raise err
      } noraise {
        _ => fail("accepted oversized environment")
      }
      assert_eq(client.query_all("SELECT id FROM pipeline_run").length(), 1)
      assert_eq(saved(create("copy", Some(first))), original)
      ignore(
        client.execute(
          "DELETE FROM pipeline_run_deployment_snapshot WHERE run_id=?",
          params=[first.id],
        ),
      )
      assert_eq(saved(create("legacy", Some(first))), "{}")
      client.batch_execute(
        (
          #|UPDATE deployment_environment_variable SET value='' WHERE name='F';
          #|INSERT INTO repository_deployment_environment(id,repository_id,name,reviewers_json)
          #|VALUES(2,1,'two','[]'),(3,1,'three','[]'),(4,1,'four','[]');
          #|INSERT INTO deployment_environment_variable(environment_id,name,value)
          #|SELECT n,name,value FROM generate_series(2,4) AS n CROSS JOIN deployment_environment_variable WHERE environment_id=1;
        ),
      )
      let base = client.with_transaction(tx => {
        @queries.encode_deployment_snapshot(
          @queries.deployment_environments(tx, repo),
        ).byte_length()
      })
      let remaining = 1048576 - base
      for id in 1..<5 {
        let size = remaining / 4 + (if id == 4 { remaining % 4 } else { 0 })
        ignore(
          client.execute(
            "UPDATE deployment_environment_variable SET value=? WHERE name='F' AND environment_id=?",
            params=["x".repeat(size), id.to_int64()],
          ),
        )
      }
      assert_eq(@utf8.encode(saved(create("full", None))).length(), 1048576)
      ignore(
        client.execute(
          "UPDATE deployment_environment_variable SET value=value||'x' WHERE name='F' AND environment_id=1",
        ),
      )
      try create("overflow", None) catch {
        @domain.BadRequest(message~) =>
          assert_eq(message, "Deployment configuration snapshot exceeds 1 MiB.")
        err => raise err
      } noraise {
        _ => fail("accepted oversized configuration")
      }
      assert_eq(client.query_all("SELECT id FROM pipeline_run").length(), 4)
    })
  })
}
