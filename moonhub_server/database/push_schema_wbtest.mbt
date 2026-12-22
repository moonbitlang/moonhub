///|
async test "baseline disables push workflows by default" {
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'test', 'Test', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'test', 'Test', 'personal');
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
    #|    '.github/workflows/test.yml',
    #|    'Old run',
    #|    'main',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/pipelines/old',
    #|    1,
    #|    'old source',
    #|    '{}'
    #|  );
  let select_repository_sql =
    // language = SQL
    #|SELECT pipeline_push_enabled
    #|FROM repository
  let list_runs_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_run
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_user_sql)
    initialize_db(pool)
    assert_false(
      (
        pool.query_one(select_repository_sql).get_name("pipeline_push_enabled") :
        Bool),
    )
    let run = pool.query_one(list_runs_sql)
    assert_true((run.get_name("trigger_event_id") : Int64?) is None)
    assert_eq((run.get_name("workflow_source") : String), "old source")
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
