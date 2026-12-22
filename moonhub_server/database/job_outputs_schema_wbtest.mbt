///|
let select_pipeline_run_sql : String =
  // language = SQL
  #|SELECT *
  #|FROM pipeline_run
  #|WHERE id = 1

///|
async test "baseline cascades job outputs when deleting runs" {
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
  let select_pipeline_job_attempt_sql =
    // language = SQL
    #|SELECT result_hash
    #|FROM pipeline_job_attempt
    #|WHERE id = 1
  let insert_pipeline_job_output_sql =
    // language = SQL
    #|INSERT INTO pipeline_job_output (job_id, attempt_id, outputs_json)
    #|VALUES (1, 1, '{}')
  let delete_pipeline_run_sql =
    // language = SQL
    #|DELETE FROM pipeline_run
    #|WHERE id = 1
  let select_pipeline_job_output_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_job_output
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    initialize_db(pool)
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
    let run = pool.query_one(select_pipeline_run_sql)
    assert_eq((run.get_name("status") : String), "completed")
    assert_eq((run.get_name("definition_version") : Int64), 3L)
    assert_eq(
      (
        pool.query_one(select_pipeline_job_attempt_sql).get_name("result_hash") :
        String),
      "old-hash",
    )
    assert_true(pool.query_all(select_pipeline_job_output_sql).is_empty())
    ignore(pool.execute(insert_pipeline_job_output_sql))
    ignore(pool.execute(delete_pipeline_run_sql))
    assert_true(pool.query_all(select_pipeline_job_output_sql).is_empty())
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
