///|
async test "baseline defaults provider control configuration" {
  let insert_pipeline_provider_sql =
    // language = SQL
    #|INSERT INTO pipeline_provider (name, token_hash)
    #|VALUES ('legacy', 'preserved-hash');
  let select_pipeline_provider_sql =
    // language = SQL
    #|SELECT token_hash, mode, config_revision,
    #|  repository_scope
    #|FROM pipeline_provider
    #|WHERE name = 'legacy'
  let select_pipeline_worker_sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_worker
  let select_repository_mirror_sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_mirror
  let select_mirror_ref_intent_sql =
    // language = SQL
    #|SELECT *
    #|FROM mirror_ref_intent
  let select_mirror_attempt_sql =
    // language = SQL
    #|SELECT *
    #|FROM mirror_attempt
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_pipeline_provider_sql)
    initialize_db(pool)
    let row = pool.query_one(select_pipeline_provider_sql)
    assert_eq((row.get_name("token_hash") : String), "preserved-hash")
    assert_eq((row.get_name("mode") : String), "")
    assert_eq((row.get_name("config_revision") : Int64), 0L)
    assert_eq((row.get_name("repository_scope") : String), "selected")
    assert_true(pool.query_all(select_pipeline_worker_sql).is_empty())
    assert_true(pool.query_all(select_repository_mirror_sql).is_empty())
    assert_true(pool.query_all(select_mirror_ref_intent_sql).is_empty())
    assert_true(pool.query_all(select_mirror_attempt_sql).is_empty())
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
