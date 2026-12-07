///|
async test "Viewed migration upgrades schema 64 identically to fresh initialization" {
  @test_support.with_ssh_test_db(pool => {
    let fresh = pool.with_client(client => {
      let row = client.query_one(
        "SELECT sql FROM sqlite_schema WHERE name='merge_viewed_file'",
      )
      let sql : String = row.get_name("sql")
      revert_team_membership_invitation_schema(client)
      client.batch_execute(
        "DROP INDEX merge_discussion_file_cursor; DROP TABLE merge_viewed_file; PRAGMA user_version=64;",
      )
      sql
    })
    initialize_db(pool)
    initialize_db(pool)
    pool.with_client(client => {
      assert_eq(
        (
          client.query_one("PRAGMA user_version").get_name("user_version") :
          Int64),
        database_schema_version,
      )
      assert_eq(
        (
          client
          .query_one(
            "SELECT sql FROM sqlite_schema WHERE name='merge_viewed_file'",
          )
          .get_name("sql") : String),
        fresh,
      )
      assert_true(client.query_all("PRAGMA foreign_key_check").is_empty())
    })
  })
}
