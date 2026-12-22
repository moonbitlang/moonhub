///|
async test "baseline defaults workflow scheduling columns" {
  let select_upper_id_sql =
    // language = SQL
    #|SELECT upper_id
    #|FROM pipeline_reconciliation
  let select_pipeline_schedule_config_sql =
    // language = SQL
    #|SELECT rule_snapshot::text
    #|FROM pipeline_schedule_config
  let select_pipeline_schedule_retry_sql =
    // language = SQL
    #|SELECT allowed_rules::text
    #|FROM pipeline_schedule_retry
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
    #|  definition_json
    #|)
    #|VALUES
    #|  (
    #|    1,
    #|    1,
    #|    1,
    #|    1,
    #|    '.github/workflows/check.yml',
    #|    'Legacy',
    #|    'main',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/pipelines/old',
    #|    2,
    #|    'old source',
    #|    '{}'
    #|  );
    #|
    #|INSERT INTO pipeline_schedule_config (repository_id, actor_id, enabled, polled_minute, last_error)
    #|VALUES (1, 1, TRUE, 42, 'old error');
    #|
    #|INSERT INTO pipeline_job (id, run_id, job_key, ordinal, status)
    #|VALUES (1, 1, 'build', 0, 'queued');
  let update_pipeline_reconciliation_sql =
    // language = SQL
    #|UPDATE pipeline_reconciliation
    #|SET after_id = 3,
    #|  upper_id = 8;
    #|
    #|INSERT INTO pipeline_schedule_retry (repository_id, minute)
    #|VALUES (1, 42)
  let select_pipeline_reconciliation_sql =
    // language = SQL
    #|SELECT
    #|  after_id,
    #|  upper_id,
    #|  polled_minute,
    #|  minute,
    #|  last_error,
    #|  scan_revision,
    #|  rule_snapshot IS NULL
    #|  AND allowed_rules IS NULL AS unknown_rules
    #|FROM pipeline_reconciliation
    #|CROSS JOIN pipeline_schedule_config
    #|JOIN pipeline_schedule_retry USING (repository_id)
  let select_pipeline_job_sql =
    // language = SQL
    #|SELECT matrix_group, max_parallel, matrix_fail_fast
    #|FROM pipeline_job
    #|WHERE id = 1
  let select_pipeline_run_schedule_sql =
    // language = SQL
    #|SELECT run_id
    #|FROM pipeline_run_schedule
  let select_workflow_source_sql =
    // language = SQL
    #|SELECT workflow_source
    #|FROM pipeline_run
    #|WHERE id = 1
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    {
      assert_eq(
        (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
        database_schema_version,
      )
      assert_true(pool.query_all(select_pipeline_run_schedule_sql).is_empty())
    }
    {
      assert_eq(
        (pool.query_one(select_upper_id_sql).get_name("upper_id") : Int64),
        0L,
      )
      assert_true(
        pool.query_all(select_pipeline_schedule_config_sql).is_empty(),
      )
      assert_true(pool.query_all(select_pipeline_schedule_retry_sql).is_empty())
      pool.batch_execute(insert_user_sql)
    }
    initialize_db(pool)
    pool.batch_execute(update_pipeline_reconciliation_sql)
    initialize_db(pool)
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
    let state = pool.query_one(select_pipeline_reconciliation_sql)
    assert_true(state.get_name("unknown_rules"))
    assert_eq((state.get_name("after_id") : Int64), 3L)
    assert_eq((state.get_name("upper_id") : Int64), 8L)
    assert_eq((state.get_name("polled_minute") : Int64), 42L)
    assert_eq((state.get_name("minute") : Int64), 42L)
    assert_eq((state.get_name("last_error") : String), "old error")
    assert_eq((state.get_name("scan_revision") : Int64), 0L)
    let row = pool.query_one(select_pipeline_job_sql)
    assert_eq((row.get_name("matrix_group") : String), "")
    assert_eq((row.get_name("max_parallel") : Int64), 256L)
    assert_false((row.get_name("matrix_fail_fast") : Bool))
    assert_true(pool.query_all(select_pipeline_run_schedule_sql).is_empty())
    assert_eq(
      (
        pool.query_one(select_workflow_source_sql).get_name("workflow_source") :
        String),
      "old source",
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
