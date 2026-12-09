///|
async test "database query_one requires exactly one row" {
  let db = SQLite(@sqlite.SqliteDriver::open(":memory:"))
  defer db.close()
  db.with_client(client => {
    let row = client.query_one("SELECT 42 AS answer")
    assert_eq((row.get_name("answer") : Int64), 42L)
    for sql in ["SELECT 1 WHERE 0", "SELECT 1 UNION ALL SELECT 2"] {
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
}

///|
async test "immediate transactions roll back failures and allow the next transaction" {
  let db = SQLite(@sqlite.SqliteDriver::open(":memory:"))
  defer db.close()
  db.with_client(client => {
    client.batch_execute("CREATE TABLE item (id INTEGER PRIMARY KEY)")
    let rejected = try {
      client.with_transaction(
        tx => {
          ignore(tx.execute("INSERT INTO item VALUES (1)"))
          ignore(tx.execute("INSERT INTO item VALUES (1)"))
        },
        immediate=true,
      )
      false
    } catch {
      @moondb.QueryError(_) => true
      err => raise err
    }
    assert_true(rejected)
    assert_true(client.query_all("SELECT * FROM item").is_empty())
    client.with_transaction(
      tx => {
        ignore(tx.execute("INSERT INTO item VALUES (2)"))
        assert_eq(tx.query_all("SELECT * FROM item").length(), 1)
      },
      immediate=true,
    )
    assert_eq(
      (client.query_one("SELECT id FROM item").get_name("id") : Int64),
      2L,
    )
  })
}

///|
async test "SQLite read snapshots defer the read lock and clean up after errors and cancellation" {
  let temporary = @fs.tmpdir(prefix="moonhub-snapshot-")
  defer @fs.rmdir(temporary, recursive=true)
  @async.with_task_group(group => {
    let db = new_db_pool({ path: temporary + "/read.db", }, group)
    let writer = new_db_pool({ path: temporary + "/read.db", }, group)
    defer db.close()
    defer writer.close()
    db.with_client(client => {
      client.batch_execute(
        "PRAGMA journal_mode=WAL; CREATE TABLE item(id INTEGER); INSERT INTO item VALUES(1)",
      )
      client.with_read_snapshot(snapshot => {
        // BEGIN must not reserve a write lock or establish a view before SELECT.
        writer.with_client(other => {
          ignore(other.execute("UPDATE item SET id=2"))
        })
        assert_eq(
          (snapshot.query_one("SELECT id FROM item").get_name("id") : Int64),
          2L,
        )
        writer.with_client(other => {
          ignore(other.execute("UPDATE item SET id=3"))
        })
        assert_eq(
          (snapshot.query_one("SELECT id FROM item").get_name("id") : Int64),
          2L,
        )
        assert_true(
          snapshot.query_opt("SELECT id FROM item WHERE id=9") is None,
        )
      })
      try
        client.with_read_snapshot(snapshot => {
          ignore(snapshot.query_all("SELECT * FROM missing_snapshot_table"))
        })
      catch {
        @moondb.QueryError(_) => ()
        err => raise err
      } noraise {
        _ => fail("missing table accepted")
      }
      let entered : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let blocked : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let task = group.spawn(allow_failure=true, () => {
        client.with_read_snapshot(snapshot => {
          ignore(snapshot.query_one("SELECT id FROM item"))
          entered.put(())
          blocked.get()
        })
      })
      entered.get()
      task.cancel()
      try task.wait() catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      } noraise {
        _ => fail("snapshot task was not cancelled")
      }
      client.with_transaction(
        tx => ignore(tx.execute("UPDATE item SET id=4")),
        immediate=true,
      )
      assert_eq(
        (client.query_one("SELECT id FROM item").get_name("id") : Int64),
        4L,
      )
    })
  })
}
