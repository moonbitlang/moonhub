///|
async test "database query_one requires exactly one row" {
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@test_support.test_database_config(group),
    )
    defer db.close()
    db.with_client(client => {
      let row = client.query_one("SELECT 42 AS answer")
      assert_eq((row.get_name("answer") : Int64), 42L)
      for sql in ["SELECT 1 WHERE false", "SELECT 1 UNION ALL SELECT 2"] {
        let rejected = try {
          ignore(client.query_one(sql))
          false
        } catch {
          @moondb.QueryError(_) => true
          err => raise err
        }
        assert_true(rejected)
      }
    })
  })
}

///|
async test "write transactions roll back failures and allow the next transaction" {
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@test_support.test_database_config(group),
    )
    defer db.close()
    db.with_client(client => {
      client.batch_execute("CREATE TABLE item (id INTEGER PRIMARY KEY)")
      let rejected = try {
        client.with_transaction(tx => {
          ignore(tx.execute("INSERT INTO item VALUES (1)"))
          ignore(tx.execute("INSERT INTO item VALUES (1)"))
        })
        false
      } catch {
        @moondb.Server(detail) => detail.sqlstate == Some("23505")
        err => raise err
      }
      assert_true(rejected)
      assert_true(client.query_all("SELECT * FROM item").is_empty())
      client.with_transaction(tx => {
        ignore(tx.execute("INSERT INTO item VALUES (2)"))
        assert_eq(tx.query_all("SELECT * FROM item").length(), 1)
      })
      assert_eq(
        (client.query_one("SELECT id FROM item").get_name("id") : Int64),
        2L,
      )
    })
  })
}

///|
async test "write coordination is shared on reopen and isolated across cloned databases" {
  if @env.get_env_var("MOONHUB_TEST_CLONE_DATABASES") == Some("1") {
    @async.with_task_group(group => {
      let config = @test_support.test_database_config(group, initialized=true)
      let first = open_configured_database(group, postgres_config=config)
      defer first.close()
      let reopened = open_configured_database(group, postgres_config=config)
      defer reopened.close()
      let second = @test_support.open_test_database(group)
      defer second.close()
      first.with_client(writer => {
        writer.with_transaction(_ => {
          reopened.with_client(other => {
            let row = other.query_one(
              "SELECT pg_try_advisory_xact_lock(6430126808) AS acquired",
            )
            assert_false(row.get_name("acquired"))
          })
          @async.with_timeout(5000, () => {
            second.with_client(other => {
              other.with_transaction(tx => {
                assert_true(tx.query_all("SELECT id FROM team").is_empty())
              })
            })
          })
        })
      })
    })
  }
}
