///|
async test "saved runner images follow resolved expanded job identities" {
  @test_support.with_ssh_test_db(pool => {
    pool.with_client(client => {
      client.batch_execute(
        (
          #|INSERT INTO pipeline_run(id,repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json)
          #|VALUES (1,1,1,1,'.github/workflows/main.yml','Main','main','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','refs/pipeline/1',1,'old','{}');
          #|INSERT INTO pipeline_run_saved_environment(run_id,job_key,environment_json,expanded_identity_json)
          #|VALUES (1,'static','{}',NULL),
          #|       (1,'build[1]','{}',json_array('{"target": "same"}'::text,NULL::text,'["linux"]'::text,''::text,false)::text),
          #|       (1,'build[2]','{}',json_array('{"target": "old"}'::text,NULL::text,'["linux"]'::text,''::text,false)::text),
          #|       (1,'build[3]','{}',json_array('{"target": "same"}'::text,NULL::text,'["linux"]'::text,''::text,false)::text);
          #|INSERT INTO pipeline_job(id,run_id,job_key,ordinal,status)
          #|VALUES (1,1,'static',0,'waiting'),(2,1,'build[1]',1,'waiting'),(3,1,'build[2]',2,'waiting'),(4,1,'build[3]',3,'waiting');
          #|INSERT INTO pipeline_job_definition(job_id,definition_json)
          #|VALUES (2,'{"matrix":{"target":"same"},"runs_on":["linux"],"runner_group":""}'),
          #|       (3,'{"matrix":{"target":"new"},"runs_on":["linux"],"runner_group":""}'),
          #|       (4,'{"matrix":{"target":"same"},"runs_on":["windows"],"runner_group":""}');
        ),
      )
      let pinned : Array[String] = client
        .query_all(
          "SELECT j.job_key FROM pipeline_job_environment e JOIN pipeline_job j ON j.id=e.job_id ORDER BY j.ordinal",
        )
        .map(row => row.get_name("job_key"))
      assert_eq(pinned, ["static", "build[1]"])
    })
  })
}

///|
async test "current schema initialization preserves data and schema" {
  @test_support.with_ssh_test_db(fresh=true, pool => {
    pool.with_client(client => {
      client.batch_execute(
        (
          #|INSERT INTO session(user_id,token_hash,expires_at) VALUES(1,'existing-session','2099-01-01');
          #|INSERT INTO email_outbox(to_email,subject,body) VALUES('alice@example.com','Existing mail','Preserved body');
          #|UPDATE "user" SET created_at='2024-01-02 03:04:05' WHERE id=1;
        ),
      )
    })
    let before : Array[(String, String)] = pool.with_client(client => {
      client
      .query_all(
        "SELECT relname::text AS name, oid::text AS object_id FROM pg_class WHERE relnamespace=current_schema()::regnamespace ORDER BY relname",
      )
      .map(row => (row.get_name("name"), row.get_name("object_id")))
    })
    initialize_db(pool)
    initialize_db(pool)
    pool.with_client(client => {
      let after : Array[(String, String)] = client
        .query_all(
          "SELECT relname::text AS name, oid::text AS object_id FROM pg_class WHERE relnamespace=current_schema()::regnamespace ORDER BY relname",
        )
        .map(row => (row.get_name("name"), row.get_name("object_id")))
      assert_eq(after, before)
      assert_eq(
        (
          client
          .query_one("SELECT created_at FROM \"user\" WHERE id=1")
          .get_name("created_at") : String),
        "2024-01-02 03:04:05",
      )
      assert_eq(
        (
          client
          .query_one("SELECT token_hash FROM session")
          .get_name("token_hash") : String),
        "existing-session",
      )
      assert_eq(
        (
          client.query_one("SELECT body FROM email_outbox").get_name("body") :
          String),
        "Preserved body",
      )
      assert_eq(client.query_all("SELECT id FROM repository").length(), 2)
      assert_true(
        client.query_all(@test_support.unvalidated_foreign_keys).is_empty(),
      )
    })
  })
}
