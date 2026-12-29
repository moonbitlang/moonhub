///|
async test "PostgreSQL bound parameters, row types and transaction rollback" {
  let select_params_sql =
    // language = SQL
    #|SELECT
    #|  $1::text AS text,
    #|  $2::bigint AS number,
    #|  $3::boolean AS yes,
    #|  NULL::text AS missing,
    #|  'literal ?' AS literal
  let aggregate_values_sql =
    // language = SQL
    #|SELECT
    #|  SUM(n)::bigint AS total,
    #|  max(n) AS high,
    #|  min(n) AS low,
    #|  ($4::text::jsonb ->> 'missing') IS NULL AS missing
    #|FROM (VALUES ($1::bigint), ($2), ($3)) AS numbers(n)
  let create_moonhub_test_rollback_sql =
    // language = SQL
    #|CREATE TABLE moonhub_test_rollback (id bigint PRIMARY KEY)
  let insert_moonhub_test_rollback_sql =
    // language = SQL
    #|INSERT INTO moonhub_test_rollback
    #|VALUES ($1)
  let find_rollback_table_sql =
    // language = SQL
    #|SELECT to_regclass('moonhub_test_rollback')::text AS name
  guard @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(config) else {
    fail("MOONHUB_TEST_POSTGRES_CONFIG is required")
  }
  @async.with_task_group(group => {
    let db = open_configured_database(group, postgres_config=config)
    defer db.close()
    let hello = db.query_one(select_params_sql, params=["d'Artagnan", 42L, true])
    assert_eq((hello.get_name("text") : String), "d'Artagnan")
    assert_eq((hello.get_name("number") : Int64), 42L)
    assert_eq((hello.get_name("literal") : String), "literal ?")
    assert_true((hello.get_name("yes") : Bool))
    assert_eq((hello.get_name("missing") : String?), None)
    let absent : Int64? = None
    let bounds = db.query_one(aggregate_values_sql, params=[
      9223372036854775807L, -9223372036854775808L, absent, "{}",
    ])
    assert_eq((bounds.get_name("total") : Int64), -1L)
    assert_eq((bounds.get_name("high") : Int64), 9223372036854775807L)
    assert_eq((bounds.get_name("low") : Int64), -9223372036854775808L)
    assert_true(bounds.get_name("missing"))
    let failed = try {
      db.with_transaction(tx => {
        ignore(tx.execute(create_moonhub_test_rollback_sql))
        ignore(tx.execute(insert_moonhub_test_rollback_sql, params=[42L]))
        ignore(tx.execute(insert_moonhub_test_rollback_sql, params=[42L]))
      })
      false
    } catch {
      @pgclient.Database(detail) => detail.code == Some("23505")
      error => raise error
    }
    assert_true(failed)
    let result = db.query_one(find_rollback_table_sql)
    assert_eq((result.get_name("name") : String?), None)
  })
}

///|
async test "PostgreSQL read snapshots bypass write coordination and retain one view" {
  let update_user_sql =
    // language = SQL
    #|UPDATE "user"
    #|SET display_name = 'Updated'
    #|WHERE id = 1
  let query_sql =
    // language = SQL
    #|SELECT
    #|  current_setting('transaction_isolation') AS isolation,
    #|  current_setting('transaction_read_only') AS read_only
  let select_display_name_sql =
    // language = SQL
    #|SELECT display_name
    #|FROM "user"
    #|WHERE id = 1
  @db_test.with_ssh_test_db(db => {
    @async.with_timeout(5000, () => {
      @async.with_task_group(group => {
        let writer_ready : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
        let allow_write : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
        let written : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
        let writer = group.spawn(() => {
          db.with_transaction(tx => {
            tx.lock(Namespace("alice"))
            writer_ready.put(())
            allow_write.get()
            ignore(tx.execute(update_user_sql))
          })
          written.put(())
        })
        writer_ready.get()
        db.with_read_snapshot(snapshot => {
          let settings = snapshot.query_one(query_sql)
          assert_eq(
            (settings.get_name("isolation") : String),
            "repeatable read",
          )
          assert_eq((settings.get_name("read_only") : String), "on")
          assert_eq(
            (
              snapshot
              .query_one(select_display_name_sql)
              .get_name("display_name") : String),
            "Alice",
          )
          allow_write.put(())
          // The writer must commit while the snapshot remains open.
          written.get()
          assert_eq(
            (
              snapshot
              .query_one(select_display_name_sql)
              .get_name("display_name") : String),
            "Alice",
          )
        })
        writer.wait()
        assert_eq(
          (
            db.query_one(select_display_name_sql).get_name("display_name") :
            String),
          "Updated",
        )
      })
    })
  })
}

///|
async test "PostgreSQL read snapshot errors and cancellation return the only connection" {
  let create_snapshot_write_is_forbidden_sql =
    // language = SQL
    #|CREATE TABLE snapshot_write_is_forbidden (id bigint)
  let select_one_sql =
    // language = SQL
    #|SELECT 1::bigint AS n
  let probe_sql =
    // language = SQL
    #|SELECT 1
  let select_two_sql =
    // language = SQL
    #|SELECT 2::bigint AS n
  guard @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(config) else {
    fail("MOONHUB_TEST_POSTGRES_CONFIG is required")
  }
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let db = open_configured_database(
        group,
        postgres_config=config,
        connections=1,
      )
      defer db.close()
      {
        let rejected = try {
          db.with_read_snapshot(snapshot => {
            ignore(snapshot.query_all(create_snapshot_write_is_forbidden_sql))
          })
          false
        } catch {
          @pgclient.Database(detail) => detail.code == Some("25006")
          err => raise err
        }
        assert_true(rejected)
        assert_eq((db.query_one(select_one_sql).get_name("n") : Int64), 1L)
      }
      let entered : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let blocked : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let task = group.spawn(allow_failure=true, () => {
        db.with_read_snapshot(snapshot => {
          ignore(snapshot.query_one(probe_sql))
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
      db.with_read_snapshot(snapshot => {
        assert_eq(
          (snapshot.query_one(select_two_sql).get_name("n") : Int64),
          2L,
        )
      })
    })
  })
}

///|
async test "PostgreSQL pool preserves prepared statements across checkouts without leaking transaction settings" {
  let cached_probe_sql =
    // language = SQL
    #|SELECT $1::bigint + 1 AS next_value
  let count_prepared_sql =
    // language = SQL
    #|SELECT count(*)::bigint AS count
    #|FROM pg_prepared_statements
    #|WHERE statement = $1
  let set_local_timeout_sql =
    // language = SQL
    #|SET LOCAL lock_timeout = '123ms'
  let show_lock_timeout_sql =
    // language = SQL
    #|SELECT current_setting('lock_timeout') AS lock_timeout
  @async.with_task_group(group => {
    let db = open_configured_database(
      group,
      connections=1,
      postgres_config=@db_test.test_database_config(group),
    )
    defer db.close()
    let pool_config = db.pool.config()
    assert_eq(pool_config.health_check, Passive)
    assert_eq(pool_config.reset_policy, PreserveSession)
    assert_eq(pool_config.queue_mode, @pgpool.QueueMode::lifo())
    let baseline_timeout : String = db
      .query_one(show_lock_timeout_sql)
      .get_name("lock_timeout")
    assert_eq(
      (
        db.query_one(cached_probe_sql, params=[41L]).get_name("next_value") :
        Int64),
      42L,
    )
    assert_eq(
      (
        db.query_one(cached_probe_sql, params=[99L]).get_name("next_value") :
        Int64),
      100L,
    )
    let cached_count : Int64 = db
      .query_one(count_prepared_sql, params=[cached_probe_sql])
      .get_name("count")
    assert_eq(cached_count, 1L)
    let rejected = try {
      db.with_transaction(tx => {
        tx.batch_execute(set_local_timeout_sql)
        assert_eq(
          (tx.query_one(show_lock_timeout_sql).get_name("lock_timeout") : String),
          "123ms",
        )
        raise @domain.BadRequest(message="abort transaction")
      })
      false
    } catch {
      @domain.BadRequest(_) => true
      err => raise err
    }
    assert_true(rejected)
    assert_eq(
      (db.query_one(show_lock_timeout_sql).get_name("lock_timeout") : String),
      baseline_timeout,
    )
    let cached_after_rollback : Int64 = db
      .query_one(count_prepared_sql, params=[cached_probe_sql])
      .get_name("count")
    assert_eq(cached_after_rollback, 1L)
  })
}
