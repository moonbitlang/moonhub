///|
async test "step timing preserves historical NULLs and repeats safely" {
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'legacy', 'Legacy', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'legacy', 'Legacy', 'personal');
    #|
    #|INSERT INTO repository (id, team_id, name, visibility)
    #|VALUES (1, 1, 'repo', 'private');
    #|
    #|INSERT INTO pipeline_run (
    #|  id,
    #|  repository_id,
    #|  number,
    #|  requested_by_user_id,
    #|  workflow_path,
    #|  workflow_name,
    #|  source_branch,
    #|  commit_sha,
    #|  source_ref,
    #|  definition_version,
    #|  workflow_source,
    #|  definition_json,
    #|  status,
    #|  conclusion
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    1,
    #|    1,
    #|    '.github/workflows/ci.yml',
    #|    'Old',
    #|    'main',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/pipelines/old',
    #|    3,
    #|    'source',
    #|    '{}',
    #|    'completed',
    #|    'success'
    #|  );
    #|
    #|INSERT INTO pipeline_job (id, run_id, job_key, ordinal, status, conclusion)
    #|VALUES (1, 1, 'build', 0, 'completed', 'success');
    #|
    #|INSERT INTO pipeline_job_attempt (id, job_id, number, status, conclusion, result_hash, finished_at)
    #|VALUES (1, 1, 1, 'completed', 'success', 'old-hash', '2026-11-06');
    #|
    #|INSERT INTO pipeline_step (attempt_id, step_id, ordinal, state)
    #|VALUES (1, 'check', 0, 'success');
  let select_pipeline_step_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_step
    #|WHERE attempt_id = 1
  let select_pipeline_job_attempt_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_job_attempt
    #|WHERE id = 1
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    initialize_db(pool)
    let row = pool.query_one(select_pipeline_step_sql)
    assert_eq((row.get_name("started_at_ms") : Int64?), None)
    assert_eq((row.get_name("finished_at_ms") : Int64?), None)
    assert_eq((row.get_name("state") : String), "success")
    let attempt = pool.query_one(select_pipeline_job_attempt_sql)
    assert_eq((attempt.get_name("finished_at_ms") : Int64?), None)
    assert_eq((attempt.get_name("finished_at") : String), "2026-11-06")
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
  })
}
