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

///|
async test "PostgreSQL read snapshots bypass write coordination and retain one view" {
  guard @test_support.postgres_test_configured() else { return }
  @test_support.with_ssh_test_db(db => {
    @async.with_timeout(5000, () => {
      @async.with_task_group(group => {
        let writer_ready : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
        let allow_write : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
        let written : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
        let writer = group.spawn(() => {
          db.with_client(client => {
            client.with_transaction(tx => {
              // Acquiring the existing transaction also acquires the global lock.
              writer_ready.put(())
              allow_write.get()
              ignore(
                tx.execute(
                  "UPDATE \"user\" SET display_name='Updated' WHERE id=1",
                ),
              )
            })
          })
          written.put(())
        })
        writer_ready.get()
        db.with_client(client => {
          client.with_read_snapshot(snapshot => {
            let settings = snapshot.query_one(
              "SELECT current_setting('transaction_isolation') AS isolation, current_setting('transaction_read_only') AS read_only",
            )
            assert_eq(
              (settings.get_name("isolation") : String),
              "repeatable read",
            )
            assert_eq((settings.get_name("read_only") : String), "on")
            assert_eq(
              (
                snapshot
                .query_one("SELECT display_name FROM \"user\" WHERE id=1")
                .get_name("display_name") : String),
              "Alice",
            )
            allow_write.put(())
            // The writer must commit while the snapshot remains open.
            written.get()
            assert_eq(
              (
                snapshot
                .query_one("SELECT display_name FROM \"user\" WHERE id=1")
                .get_name("display_name") : String),
              "Alice",
            )
          })
        })
        writer.wait()
        db.with_client(client => {
          assert_eq(
            (
              client
              .query_one("SELECT display_name FROM \"user\" WHERE id=1")
              .get_name("display_name") : String),
            "Updated",
          )
        })
      })
    })
  })
}

///|
async test "PostgreSQL read snapshot errors and cancellation return the only connection" {
  guard @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(config) else {
    return
  }
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let db = open_configured_database(
        group,
        { path: ":memory:", },
        postgres_config=config,
        connections=1,
      )
      defer db.close()
      db.with_client(client => {
        let rejected = try {
          client.with_read_snapshot(snapshot => {
            ignore(
              snapshot.query_all(
                "CREATE TABLE snapshot_write_is_forbidden(id bigint)",
              ),
            )
          })
          false
        } catch {
          @moondb.Server(detail) => detail.sqlstate == Some("25006")
          err => raise err
        }
        assert_true(rejected)
        assert_eq((client.query_one("SELECT 1 AS n").get_name("n") : Int64), 1L)
      })
      let entered : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let blocked : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
      let task = group.spawn(allow_failure=true, () => {
        db.with_client(client => {
          client.with_read_snapshot(snapshot => {
            ignore(snapshot.query_one("SELECT 1"))
            entered.put(())
            blocked.get()
          })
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
      db.with_client(client => {
        client.with_read_snapshot(snapshot => {
          assert_eq(
            (snapshot.query_one("SELECT 2 AS n").get_name("n") : Int64),
            2L,
          )
        })
      })
    })
  })
}

///|
async test "PostgreSQL schema 68 through 70 upgrades run timing and initializes repeatedly" {
  guard @test_support.postgres_test_configured() else { return }
  for version in [68L, 69L, 70L] {
    @test_support.with_ssh_test_db(db => {
      db.with_client(client => {
        @test_support.revert_mirror_branch_schema(client)
        client.batch_execute(
          "ALTER TABLE pipeline_run DROP COLUMN finished_at_ms",
        )
        if version < 70L {
          client.batch_execute(
            "ALTER TABLE pipeline_step DROP COLUMN started_at_ms; ALTER TABLE pipeline_step DROP COLUMN finished_at_ms; ALTER TABLE pipeline_job_attempt DROP COLUMN finished_at_ms",
          )
        }
        if version < 69L {
          client.batch_execute("DROP TABLE delegated_access_token")
        }
        ignore(
          client.execute("UPDATE moonhub_schema SET version=?", params=[version]),
        )
      })
      initialize_db(db)
      initialize_db(db)
      require_current_schema(db)
      db.with_client(client => {
        assert_true(
          client.query_all("SELECT finished_at_ms FROM pipeline_run").is_empty(),
        )
        assert_true(
          client
          .query_all("SELECT started_at_ms,finished_at_ms FROM pipeline_step")
          .is_empty(),
        )
        assert_true(
          client
          .query_all("SELECT finished_at_ms FROM pipeline_job_attempt")
          .is_empty(),
        )
        assert_true(
          client
          .query_all("SELECT token_id FROM delegated_access_token")
          .is_empty(),
        )
      })
    })
  }
}

///|
async test "PostgreSQL and SQLite upgrade schema 72 with pipeline queue indexes" {
  @test_support.with_ssh_test_db(db => {
    let postgres = @test_support.postgres_test_configured()
    db.with_client(client => {
      @test_support.revert_mirror_branch_schema(client)
      client.batch_execute(
        "DROP INDEX pipeline_run_active; DROP INDEX pipeline_concurrency_unadmitted_run;",
      )
      client.batch_execute(
        if postgres {
          "UPDATE moonhub_schema SET version=72"
        } else {
          "PRAGMA user_version=72"
        },
      )
    })
    initialize_db(db)
    initialize_db(db)
    require_current_schema(db)
    db.with_client(client => {
      let source = if postgres {
        "SELECT indexname::text AS name FROM pg_indexes WHERE schemaname=current_schema()"
      } else {
        "SELECT name FROM sqlite_schema WHERE type='index'"
      }
      let indexes = client.query_all(
        "SELECT name FROM (\{source}) AS index_catalog WHERE name IN ('pipeline_concurrency_unadmitted_run','pipeline_run_active') ORDER BY name",
      )
      assert_eq(indexes.map(row => (row.get_name("name") : String)), [
        "pipeline_concurrency_unadmitted_run", "pipeline_run_active",
      ])
    })
  })
}

///|
async test "PostgreSQL and SQLite install commit indexes atomically from schema 73" {
  @test_support.with_ssh_test_db(db => {
    let postgres = @test_support.postgres_test_configured()
    let catalog = if postgres {
      "SELECT indexname::text AS name FROM pg_indexes WHERE schemaname=current_schema()"
    } else {
      "SELECT name FROM sqlite_schema WHERE type='index'"
    }
    let sql = "SELECT name FROM (\{catalog}) AS indexes WHERE name IN ('merge_request_merged_sha','merge_revision_source_sha','pipeline_run_commit_workflow') ORDER BY name"
    let expected = [
      "merge_request_merged_sha", "merge_revision_source_sha", "pipeline_run_commit_workflow",
    ]
    db.with_client(client => {
      @test_support.revert_merge_queue_schema(client)
      client.batch_execute(
        "ALTER TABLE access_token DROP COLUMN permission_set",
      )
      assert_eq(
        client.query_all(sql).map(row => (row.get_name("name") : String)),
        expected,
      )
      for name in expected {
        client.batch_execute("DROP INDEX \{name}")
      }
      client.batch_execute(
        if postgres {
          "UPDATE moonhub_schema SET version=73"
        } else {
          "PRAGMA user_version=73"
        },
      )
      // Make the third index fail after both PR indexes have been created.
      client.batch_execute(
        "ALTER TABLE pipeline_run RENAME COLUMN commit_sha TO hidden_sha",
      )
    })
    try initialize_db(db) catch {
      _ => ()
    } noraise {
      _ => fail("unexpectedly indexed missing column")
    }
    db.with_client(client => {
      assert_true(client.query_all(sql).is_empty())
      let version = if postgres {
        "SELECT version AS user_version FROM moonhub_schema"
      } else {
        "PRAGMA user_version"
      }
      assert_eq(
        (client.query_one(version).get_name("user_version") : Int64),
        73L,
      )
      client.batch_execute(
        "ALTER TABLE pipeline_run RENAME COLUMN hidden_sha TO commit_sha",
      )
    })
    initialize_db(db)
    initialize_db(db)
    require_current_schema(db)
    db.with_client(client => {
      assert_eq(
        client.query_all(sql).map(row => (row.get_name("name") : String)),
        expected,
      )
    })
  })
}
