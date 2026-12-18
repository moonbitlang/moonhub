///|
async test "schema 79 rolls back with an active lease then quarantines old runs exactly once" {
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@test_support.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.with_client(client => {
      client.batch_execute(
        (
          #|DROP VIEW pipeline_current_run CASCADE;
          #|UPDATE moonhub_schema SET version=78;
          #|INSERT INTO "user"(id,name_key,display_name,password_hash) VALUES(1,'alice','Alice','hash');
          #|INSERT INTO team(id,name_key,display_name,kind) VALUES(1,'alice','Alice','personal');
          #|INSERT INTO repository(id,team_id,name,visibility) VALUES(1,1,'demo','private');
          #|INSERT INTO issue(repository_id,number,author_id,title,description) VALUES(1,1,1,'Preserve me','text');
          #|INSERT INTO merge_request(id,repository_id,number,author_id,title,source_branch,target_branch,current_version) VALUES(1,1,1,1,'Open','feature','main',1);
          #|INSERT INTO merge_revision(merge_request_id,version,source_sha,target_sha,base_sha) VALUES(1,1,'source','target','base');
          #|INSERT INTO merge_check(merge_request_id,version,generation,workflow_path,state,conclusion) VALUES(1,1,1,'ci.yml','completed','success'),(1,1,1,'waiting.yml','running','');
          #|INSERT INTO pipeline_run(id,repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json)
          #|VALUES(1,1,1,1,'ci.yml','CI','master',repeat('a',40),'refs/moonhub/pipelines/1',9,'legacy','{}');
          #|INSERT INTO pipeline_job(id,run_id,job_key,ordinal,status) VALUES(1,1,'test',0,'running'),(2,1,'wait',1,'waiting');
          #|INSERT INTO pipeline_job_attempt(id,job_id,number,status,token_hash) VALUES(1,1,1,'running','old');
          #|INSERT INTO pipeline_concurrency_slot(run_id,repository_id,group_key,admitted) VALUES(1,1,'deploy',1);
        ),
      )
    })
    try initialize_db(pool) catch {
      _ => ()
    } noraise {
      _ => fail("upgrade accepted an active attempt")
    }
    pool.with_client(client => {
      assert_true(
        client.query_opt("SELECT 1 FROM moonhub_schema WHERE version=78")
        is Some(_),
      )
      assert_true(
        client.query_opt("SELECT 1 FROM pipeline_concurrency_slot") is Some(_),
      )
      client.batch_execute(
        (
          #|UPDATE pipeline_job_attempt SET status='completed',conclusion='success',finished_at=datetime('now');
          #|UPDATE pipeline_job SET status='completed',conclusion='success' WHERE id=1;
        ),
      )
    })
    initialize_db(pool)
    initialize_db(pool)
    pool.with_client(client => {
      assert_true(
        client.query_opt(
          "SELECT 1 FROM merge_request WHERE id=1 AND check_generation=2 AND checks_poll_after=0",
        )
        is Some(_),
      )
      assert_true(
        client.query_opt(
          "SELECT 1 FROM collaboration_event WHERE kind='checks_failed'",
        )
        is None,
      )
      assert_true(
        client.query_opt(
          "SELECT 1 FROM pipeline_workflow_event WHERE event_name='workflow_run'",
        )
        is None,
      )
      assert_true(
        client.query_opt("SELECT 1 FROM pipeline_current_run") is None,
      )
      assert_true(
        client.query_opt(
          "SELECT 1 FROM pipeline_run WHERE id=1 AND cancel_requested=1 AND workflow_source='legacy'",
        )
        is Some(_),
      )
      assert_true(
        client.query_opt(
          "SELECT 1 FROM pipeline_job_attempt WHERE token_hash IS NOT NULL",
        )
        is None,
      )
      assert_true(
        client.query_opt("SELECT 1 FROM pipeline_concurrency_slot") is None,
      )
      assert_true(
        client.query_opt(
          "SELECT 1 FROM pipeline_job WHERE id=2 AND conclusion='cancelled'",
        )
        is Some(_),
      )
      assert_true(
        client.query_opt(
          "SELECT 1 FROM issue WHERE title='Preserve me' AND author_id=1 AND repository_id=1",
        )
        is Some(_),
      )
    })
  })
}
