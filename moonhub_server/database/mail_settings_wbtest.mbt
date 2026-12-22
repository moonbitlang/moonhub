///|
async test "baseline defaults mail settings and preserves SSH settings" {
  let insert_site_settings_sql =
    // language = SQL
    #|INSERT INTO site_settings (id, ssh_public_host, ssh_public_port)
    #|VALUES (1, 'git.example.com', 2222);
  @async.with_task_group(group => {
    let pool = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer pool.close()
    initialize_db(pool)
    pool.batch_execute(insert_site_settings_sql)
    initialize_db(pool)
    assert_eq(
      @repository.effective_ssh_endpoint(
        pool, @repository.no_ssh_address_config,
      )
      .unwrap()
      .authority(),
      "git.example.com:2222",
    )
    assert_eq(@mail.load_mail_settings(pool).transport, "file")
    assert_eq(@mail.load_mail_settings(pool).smtp.port, 587)
    assert_eq(
      (pool.query_one(select_moonhub_schema_sql).get_name("version") : Int64),
      database_schema_version,
    )
  })
}
