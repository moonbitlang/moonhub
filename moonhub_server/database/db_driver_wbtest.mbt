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
    #|FROM namespace
  if @env.get_env_var("MOONHUB_TEST_CLONE_DATABASES") == Some("1") {
    @async.with_task_group(group => {
      let config = @db_test.test_database_config(group, initialized=true)
      let first = open_configured_database(group, postgres_config=config)
      defer first.close()
      let reopened = open_configured_database(group, postgres_config=config)
      defer reopened.close()
      let second = @db_test.open_test_database(group)
      defer second.close()

      first.with_transaction(holder => {
        ignore(holder.query_one(query_sql))
        holder.lock(Schedule(1L))
        reopened.with_transaction(tx => {
          assert_false(tx.try_lock(Schedule(1L)))
          assert_true(tx.try_lock(Schedule(2L)))
        })
        @async.with_timeout(5000, () => {
          second.with_transaction(tx => {
            assert_true(tx.try_lock(Schedule(1L)))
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

///|
async test "only explicitly replayable transactions retry after rollback" {
  let conflict =
    // language = SQL
    #|DO $$ BEGIN RAISE EXCEPTION 'retry fixture' USING ERRCODE='40001'; END $$
  let settings =
    // language = SQL
    #|SELECT current_setting('transaction_isolation') AS isolation,
    #| current_setting('lock_timeout') AS budget
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      connections=1,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    let mut attempts = 0
    try
      db.with_transaction(tx => {
        attempts += 1
        tx.batch_execute(conflict)
      })
    catch {
      err => assert_true(write_failure(err) is Serialization)
    } noraise {
      _ => fail("expected serialization failure")
    }
    assert_eq(attempts, 1)
    attempts = 0
    db.with_retryable_transaction(tx => {
      attempts += 1
      if attempts < 3 {
        tx.batch_execute(conflict)
      }
      let row = tx.query_one(settings)
      assert_eq((row.get_name("isolation") : String), "read committed")
      assert_eq((row.get_name("budget") : String), "5s")
    })
    assert_eq(attempts, 3)
  })
}

///|
async test "shared resources coexist and timed out writes roll back without replay" {
  let budget =
    // language = SQL
    #|SET LOCAL lock_timeout='100ms'
  @async.with_task_group(group => {
    let db = @db_test.open_test_database(group)
    defer db.close()
    let mut attempts = 0
    db.with_transaction(holder => {
      holder.lock_all(shared=[Schedule(1L), Schedule(2L)], exclusive=[
        Schedule(2L),
      ])
      try
        db.with_retryable_transaction(tx => {
          attempts += 1
          assert_true(tx.try_lock(Schedule(1L), shared=true))
          assert_false(tx.try_lock(Schedule(2L), shared=true))
          tx.batch_execute(budget)
          tx.lock(Schedule(2L))
        })
      catch {
        err => assert_true(write_failure(err) is LockTimeout)
      } noraise {
        _ => fail("acquired an exclusive lock held by another writer")
      }
    })
    assert_eq(attempts, 1)
    db.with_transaction(tx => assert_true(tx.try_lock(Schedule(2L))))
  })
}

///|
async test "a PostgreSQL deadlock rolls back one writer before its retry" {
  let create =
    // language = SQL
    #|CREATE TABLE deadlock_probe(id bigint PRIMARY KEY)
  let insert =
    // language = SQL
    #|INSERT INTO deadlock_probe VALUES ($1)
  let count =
    // language = SQL
    #|SELECT count(*) AS n FROM deadlock_probe
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      connections=2,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    db.batch_execute(create)
    let ready : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
    let proceed : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
    async fn writer(first : Int64, second : Int64) -> Int32 {
      let mut runs = 0
      db.with_retryable_transaction(tx => {
        runs += 1
        tx.lock(Schedule(first))
        ignore(tx.execute(insert, params=[first]))
        if runs == 1 {
          ready.put(())
          proceed.get()
        }
        tx.lock(Schedule(second))
      })
      runs
    }
    let one = group.spawn(() => writer(1L, 2L))
    let two = group.spawn(() => writer(2L, 1L))
    ready.get()
    ready.get()
    proceed.put(())
    proceed.put(())
    assert_eq(one.wait() + two.wait(), 3)
    assert_eq((db.query_one(count).get_name("n") : Int64), 2L)
  })
}
