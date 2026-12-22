///|
async test "baseline preserves repository variables and cascades deletion" {
  let insert_repository_secret_sql =
    // language = SQL
    #|INSERT INTO repository_secret (repository_id, name, value, branch, workflow_path)
    #|VALUES (1, 'EXISTING_SECRET', 'private-value', 'main', '.github/workflows/ci.yml');
  let select_repository_secret_sql =
    // language = SQL
    #|SELECT value
    #|FROM repository_secret
    #|WHERE name = 'EXISTING_SECRET'
  let insert_repository_variable_sql =
    // language = SQL
    #|INSERT INTO repository_variable (repository_id, name, value)
    #|VALUES (1, 'REGION', 'us-east-1')
  let select_repository_variable_sql =
    // language = SQL
    #|SELECT *
    #|FROM repository_variable
  @db_test.with_ssh_test_db(fresh=true, pool => {
    pool.batch_execute(insert_repository_secret_sql)
    initialize_db(pool)
    {
      assert_eq(
        (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
        database_schema_version,
      )
      assert_true(pool.query_all(select_repository_variable_sql).is_empty())
      assert_eq(
        (pool.query_one(select_repository_secret_sql).get_name("value") : String),
        "private-value",
      )
      ignore(pool.execute(insert_repository_variable_sql))
    }
    initialize_db(pool)
    let variable = pool.query_one(select_repository_variable_sql)
    assert_eq((variable.get_name("name") : String), "REGION")
    assert_eq((variable.get_name("value") : String), "us-east-1")
    ignore(pool.execute(delete_repository_sql))
    assert_true(pool.query_all(select_repository_variable_sql).is_empty())
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
