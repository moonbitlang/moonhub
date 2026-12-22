///|
async test "database query_one requires exactly one row" {
  let select_answer_sql =
    // language = SQL
    #|SELECT 42::bigint AS answer
  let select_no_rows_sql =
    // language = SQL
    #|SELECT 1
    #|WHERE false
  let query_sql =
    // language = SQL
    #|SELECT 1
    #|UNION ALL
    #|SELECT 2
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    let row = db.query_one(select_answer_sql)
    assert_eq((row.get_name("answer") : Int64), 42L)
    for sql in [select_no_rows_sql, query_sql] {
      let rejected = try {
        ignore(db.query_one(sql))
        false
      } catch {
        @pgclient.RowCount(_) => true
        err => raise err
      }
      assert_true(rejected)
    }
  })
}

///|
let insert_item_sql : String =
  // language = SQL
  #|INSERT INTO item
  #|VALUES (1)

///|
let select_item_sql : String =
  // language = SQL
  #|SELECT id
  #|FROM item

///|
async test "write transactions roll back failures and allow the next transaction" {
  let create_item_sql =
    // language = SQL
    #|CREATE TABLE item (id BIGINT PRIMARY KEY)
  let insert_second_item_sql =
    // language = SQL
    #|INSERT INTO item
    #|VALUES (2)
  let list_items_sql =
    // language = SQL
    #|SELECT *
    #|FROM item
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    db.batch_execute(create_item_sql)
    let rejected = try {
      db.with_transaction(tx => {
        ignore(tx.execute(insert_item_sql))
        ignore(tx.execute(insert_item_sql))
      })
      false
    } catch {
      @pgclient.Database(detail) => detail.code == Some("23505")
      err => raise err
    }
    assert_true(rejected)
    assert_true(db.query_all(list_items_sql).is_empty())
    db.with_transaction(tx => {
      ignore(tx.execute(insert_second_item_sql))
      assert_eq(tx.query_all(list_items_sql).length(), 1)
    })
    assert_eq((db.query_one(select_item_sql).get_name("id") : Int64), 2L)
  })
}

///|
async test "write coordination is shared on reopen and isolated across cloned databases" {
  let query_sql =
    // language = SQL
    #|SELECT pg_try_advisory_xact_lock(6430126808) AS acquired
  let select_team_sql =
    // language = SQL
    #|SELECT id
    #|FROM team
  if @env.get_env_var("MOONHUB_TEST_CLONE_DATABASES") == Some("1") {
    @async.with_task_group(group => {
      let config = @db_test.test_database_config(group, initialized=true)
      let first = open_configured_database(group, postgres_config=config)
      defer first.close()
      let reopened = open_configured_database(group, postgres_config=config)
      defer reopened.close()
      let second = @db_test.open_test_database(group)
      defer second.close()

      first.with_transaction(_ => {
        {
          let row = reopened.query_one(query_sql)
          assert_false(row.get_name("acquired"))
        }
        @async.with_timeout(5000, () => {
          second.with_transaction(tx => {
            assert_true(tx.query_all(select_team_sql).is_empty())
          })
        })
      })
    })
  }
}

///|
async test "cancelled writes roll back and release the only connection" {
  let create_item_sql =
    // language = SQL
    #|CREATE TABLE item (id bigint PRIMARY KEY)
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let db = open_configured_database(
        group,
        connections=1,
        postgres_config=@db_test.test_database_config(group),
      )
      defer db.close()
      db.batch_execute(create_item_sql)
      let inserted : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let blocked : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let writer = group.spawn(allow_failure=true, () => {
        db.with_transaction(tx => {
          ignore(tx.execute(insert_item_sql))
          assert_true(tx.reader().query_opt(select_item_sql) is Some(_))
          inserted.put(())
          blocked.get()
        })
      })
      inserted.get()
      writer.cancel()
      try writer.wait() catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      } noraise {
        _ => fail("write was not cancelled")
      }
      db.with_transaction(tx => {
        assert_true(tx.query_opt(select_item_sql) is None)
      })
    })
  })
}
