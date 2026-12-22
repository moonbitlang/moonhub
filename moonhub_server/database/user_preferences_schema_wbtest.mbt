///|
async test "baseline preserves display preferences and account timestamps" {
  // language = SQL
  let update_user_sql =
    #|UPDATE "user"
    #|SET created_at = '2024-01-02 03:04:05'
    #|WHERE id = 1;
  // language = SQL
  let list_preferences_sql =
    #|SELECT *
    #|FROM user_preferences
  // language = SQL
  let insert_user_preferences_sql =
    #|INSERT INTO user_preferences (user_id, time_zone)
    #|VALUES (1, 'Asia/Shanghai')
  // language = SQL
  let select_user_preferences_sql =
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
