///|
async test "schema 69 timing upgrade preserves historical NULLs and repeats safely" {
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@test_support.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.with_client(client => {
      @test_support.revert_mirror_branch_schema(client)
      client.batch_execute(
        (
          #|ALTER TABLE pipeline_step DROP COLUMN started_at_ms;
          #|ALTER TABLE pipeline_step DROP COLUMN finished_at_ms;
          #|ALTER TABLE pipeline_job_attempt DROP COLUMN finished_at_ms; ALTER TABLE pipeline_run DROP COLUMN finished_at_ms;
          #|UPDATE moonhub_schema SET version=69;
          #|INSERT INTO "user"(id,name_key,display_name,password_hash) VALUES(1,'legacy','Legacy','hash');
          #|INSERT INTO team(id,name_key,display_name,kind) VALUES(1,'legacy','Legacy','personal');
          #|INSERT INTO repository(id,team_id,name,visibility) VALUES(1,1,'repo','private');
          #|INSERT INTO pipeline_run(id,repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json,status,conclusion) VALUES(1,1,1,1,'.github/workflows/ci.yml','Old','main','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','refs/moonhub/pipelines/old',3,'source','{}','completed','success');
          #|INSERT INTO pipeline_job(id,run_id,job_key,ordinal,status,conclusion) VALUES(1,1,'build',0,'completed','success');
          #|INSERT INTO pipeline_job_attempt(id,job_id,number,status,conclusion,result_hash,finished_at) VALUES(1,1,1,'completed','success','old-hash','2026-11-06');
          #|INSERT INTO pipeline_step(attempt_id,step_id,ordinal,state) VALUES(1,'check',0,'success');
        ),
      )
    })
    initialize_db(pool)
    initialize_db(pool)
    pool.with_client(client => {
      let row = client.query_one(
        "SELECT * FROM pipeline_step WHERE attempt_id=1",
      )
      assert_eq((row.get_name("started_at_ms") : Int64?), None)
      assert_eq((row.get_name("finished_at_ms") : Int64?), None)
      assert_eq((row.get_name("state") : String), "success")
      let attempt = client.query_one(
        "SELECT * FROM pipeline_job_attempt WHERE id=1",
      )
      assert_eq((attempt.get_name("finished_at_ms") : Int64?), None)
      assert_eq((attempt.get_name("finished_at") : String), "2026-11-06")
      assert_eq(
        (
          client
          .query_one("SELECT version FROM moonhub_schema")
          .get_name("version") : Int64),
        database_schema_version,
      )
    })
  })
}
