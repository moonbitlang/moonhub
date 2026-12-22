///|
async test "baseline preserves display preferences and account timestamps" {
  let update_user_sql =
    // language = SQL
    #|UPDATE "user"
    #|SET created_at = '2024-01-02 03:04:05'
    #|WHERE id = 1;
  let list_preferences_sql =
    // language = SQL
    #|SELECT *
    #|FROM user_preferences
  let insert_user_preferences_sql =
    // language = SQL
    #|INSERT INTO user_preferences (user_id, time_zone)
    #|VALUES (1, 'Asia/Shanghai')
  let select_user_preferences_sql =
    // language = SQL
    #|SELECT time_zone
    #|FROM user_preferences
    #|WHERE user_id = 1
  @db_test.with_ssh_test_db(fresh=true, pool => {
    pool.batch_execute(update_user_sql)
    initialize_db(pool)
    {
      assert_true(pool.query_all(list_preferences_sql).is_empty())
      assert_eq(
        (pool.query_one(select_user_sql).get_name("created_at") : String),
        "2024-01-02 03:04:05",
      )
      ignore(pool.execute(insert_user_preferences_sql))
    }
    initialize_db(pool)
    assert_eq(
      (
        pool.query_one(select_user_preferences_sql).get_name("time_zone") :
        String),
      "Asia/Shanghai",
    )
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
