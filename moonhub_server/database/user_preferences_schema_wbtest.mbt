///|
async test "baseline preserves display preferences and account timestamps" {
  @db_test.with_ssh_test_db(fresh=true, pool => {
    pool.batch_execute(
      "UPDATE \"user\" SET created_at='2024-01-02 03:04:05' WHERE id=1;",
    )
    initialize_db(pool)
    initialize_db(pool)
    {
      assert_true(pool.query_all("SELECT * FROM user_preferences").is_empty())
      assert_eq(
        (
          pool
          .query_one("SELECT created_at FROM \"user\" WHERE id=1")
          .get_name("created_at") : String),
        "2024-01-02 03:04:05",
      )
      ignore(
        pool.execute(
          "INSERT INTO user_preferences(user_id,time_zone) VALUES(1,'Asia/Shanghai')",
        ),
      )
    }
    initialize_db(pool)
    assert_eq(
      (
        pool
        .query_one("SELECT time_zone FROM user_preferences WHERE user_id=1")
        .get_name("time_zone") : String),
      "Asia/Shanghai",
    )
    assert_eq(
      (
        pool.query_one("SELECT version FROM moonhub_schema").get_name("version") :
        Int64),
      database_schema_version,
    )
    assert_true(@db_test.foreign_keys_valid(pool))
  })
}
