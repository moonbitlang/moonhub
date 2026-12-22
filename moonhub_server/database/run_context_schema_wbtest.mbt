///|
async test "baseline keeps missing run context explicit and immutable" {
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash)
    #|VALUES (1, 'alice', 'Alice', 'hash');
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES (1, 'alice', 'Alice', 'personal');
    #|
    #|INSERT INTO repository (id, team_id, name)
    #|VALUES (1, 1, 'demo');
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
    #|    '.github/workflows/build.yml',
    #|    'Legacy',
    #|    'master',
    #|    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    #|    'refs/moonhub/pipelines/legacy',
    #|    1,
    #|    'original source',
    #|    '{"name":"Legacy","jobs":[]}'
    #|  );
  let update_pipeline_run_sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET context_json = '{}'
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
    {
      let row = pool.query_one(select_pipeline_run_sql)
      assert_true((row.get_name("context_json") : String?) is None)
      assert_eq((row.get_name("workflow_source") : String), "original source")
      assert_eq(
        (row.get_name("definition_json") : String),
        "{\"name\":\"Legacy\",\"jobs\":[]}",
      )
      assert_true(@db_test.foreign_keys_valid(pool))
    }
    let rejected = try {
      ignore(pool.execute(update_pipeline_run_sql))
      false
    } catch {
      _ => true
    }
    assert_true(rejected)
  })
}
