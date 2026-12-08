///|
async test "PostgreSQL bound parameters, row types and transaction rollback" {
  guard @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(config) else {
    return
  }
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      { path: ":memory:", },
      postgres_config=config,
    )
    defer db.close()
    db.with_client(client => {
      let hello = client.query_one(
        "SELECT ?::text AS text, ?::bigint AS number, ?::boolean AS yes, NULL::text AS missing, 'literal ?' AS literal",
        params=["d'Artagnan", 42L, true],
      )
      assert_eq((hello.get_name("text") : String), "d'Artagnan")
      assert_eq((hello.get_name("number") : Int64), 42L)
      assert_eq((hello.get_name("literal") : String), "literal ?")
      assert_true((hello.get_name("yes") : Bool))
      assert_eq((hello.get_name("missing") : String?), None)
      let failed = try {
        client.with_transaction(tx => {
          ignore(
            tx.execute(
              "CREATE TABLE moonhub_test_rollback (id bigint PRIMARY KEY)",
            ),
          )
          ignore(
            tx.execute("INSERT INTO moonhub_test_rollback VALUES ($1)", params=[
              42L,
            ]),
          )
          ignore(
            tx.execute("INSERT INTO moonhub_test_rollback VALUES ($1)", params=[
              42L,
            ]),
          )
        })
        false
      } catch {
        @moondb.Server(detail) => detail.sqlstate == Some("23505")
        error => raise error
      }
      assert_true(failed)
      let result = client.query_one(
        "SELECT to_regclass('moonhub_test_rollback')::text AS name",
      )
      assert_eq((result.get_name("name") : String?), None)
    })
  })
}
