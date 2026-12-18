///|
pub let test_ssh_public_key : String = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB"

///|
// Bcrypt is synchronous; unrelated fixtures must not consume a Git lock's
// deadline while its holder is waiting for a subprocess. Tests still exercise
// concurrent requests and workers inside each fixture.
pub let database_test_slot : @async.Semaphore = @async.Semaphore(1)

///|
// Only scripts/start-test-postgres.sh opts in its own disposable cluster.
let clone_databases : Bool = @env.get_env_var("MOONHUB_TEST_CLONE_DATABASES") ==
  Some("1")

///|
// Serialize the first initialization across test binaries on the maintenance
// database. CREATE DATABASE must use a separate, non-transactional connection.
async fn ensure_template(
  admin : @database.DbClient,
  config : Map[String, Json],
  dir : String,
) -> Unit {
  let ready = "SELECT datallowconn FROM pg_database WHERE datname='moonhub_fixture'"
  if admin.query_opt(ready) is Some(row) &&
    !(row.get_name("datallowconn") : Bool) {
    return
  }
  admin.with_transaction(tx => {
    if tx.query_opt(ready) is Some(row) {
      guard !(row.get_name("datallowconn") : Bool) else {
        fail("unexpected unsealed fixture database")
      }
      return
    }
    let started = @env.now()
    admin.batch_execute("CREATE DATABASE moonhub_fixture TEMPLATE template0")
    errdefer @async.protect_from_cancel(() => {
      admin.batch_execute("DROP DATABASE moonhub_fixture WITH (FORCE)")
    })
    let file = dir + "/template.json"
    config["database"] = Json::string("moonhub_fixture")
    @fs.write_file(file, Json::object(config).stringify(), permission=0o600)
    @async.with_task_group(group => {
      let db = @database.open_configured_database(
        group,
        postgres_config=file,
        connections=1,
      )
      defer db.close()
      @database.initialize_db(db)
    })
    admin.batch_execute(
      "ALTER DATABASE moonhub_fixture ALLOW_CONNECTIONS false",
    )
    if @env.get_env_var("MOONHUB_TEST_POSTGRES_CONTAINER") is Some(_) {
      ignore(
        admin.execute(
          "INSERT INTO fixture_times(scenario,elapsed_ms) VALUES ('Template initialization',?)",
          params=[(@env.now() - started).reinterpret_as_int64()],
        ),
      )
    }
  })
}

///|
/// The private config follows child Git hooks and reopened connections.
/// Raw configs default to empty namespaces for schema and migration tests.
pub async fn[G] test_database_config(
  group : @async.TaskGroup[G],
  initialized~ : Bool = false,
) -> String {
  guard @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(path) &&
    !path.is_empty() else {
    fail("set MOONHUB_TEST_POSTGRES_CONFIG to a disposable PostgreSQL database")
  }
  guard @json.parse(@fs.read_file(path).text()) is Object(config) else {
    fail("invalid test database configuration")
  }
  let dir = @fs.tmpdir(prefix="moonhub-db-test-")
  group.add_defer(() => @fs.rmdir(dir, recursive=true))
  let admin = @database.open_configured_database(
    group,
    postgres_config=path,
    connections=2,
  )
  defer admin.close()
  let name : String = admin.with_client(client => {
    let name : String = client
      .query_one(
        "SELECT 'test_' || replace(gen_random_uuid()::text, '-', '') AS name",
      )
      .get_name("name")
    // Never register a DROP for a failed CREATE. Shield the gap between the
    // server acknowledging creation and registering cleanup on the task group.
    @async.protect_from_cancel(() => {
      if clone_databases {
        let template = if initialized {
          ensure_template(client, config, dir)
          "moonhub_fixture"
        } else {
          "template0"
        }
        client.batch_execute(
          "CREATE DATABASE " + name + " TEMPLATE " + template,
        )
      } else {
        client.batch_execute("CREATE SCHEMA " + name)
      }
      group.add_defer(() => {
        @async.protect_from_cancel(() => {
          @async.with_task_group(cleanup => {
            let db = @database.open_configured_database(
              cleanup,
              postgres_config=path,
              connections=1,
            )
            defer db.close()
            db.with_client(client => {
              if clone_databases {
                client.batch_execute("DROP DATABASE " + name + " WITH (FORCE)")
              } else {
                client.batch_execute("DROP SCHEMA " + name + " CASCADE")
              }
            })
          })
        })
      })
    })
    name
  })
  config[if clone_databases { "database" } else { "schema" }] = Json::string(
    name,
  )
  let file = dir + "/postgres.json"
  @fs.write_file(file, Json::object(config).stringify(), permission=0o600)
  file
}

///|
pub async fn[G] open_test_database(
  group : @async.TaskGroup[G],
  connections~ : Int32 = 8,
  fresh~ : Bool = false,
) -> @database.Database {
  let pool = @database.open_configured_database(
    group,
    connections~,
    postgres_config=test_database_config(group, initialized=!fresh),
  )
  errdefer pool.close()
  if fresh || !clone_databases {
    @database.initialize_db(pool)
  }
  pool
}

///|
pub async fn assert_foreign_keys_valid(pool : @database.Database) -> Unit {
  pool.with_client(client => {
    assert_true(client.query_all(unvalidated_foreign_keys).is_empty())
  })
}

///|
pub let unvalidated_foreign_keys : String = "SELECT conname::text FROM pg_constraint WHERE contype='f' AND connamespace=current_schema()::regnamespace AND NOT convalidated"

///|
pub async fn revert_pipeline_scheduling_schema(
  client : @database.DbClient,
) -> Unit {
  client.batch_execute(
    (
      #|DROP VIEW IF EXISTS pipeline_current_run CASCADE;
      #|DROP TABLE pipeline_schedule_retry, pipeline_reconciliation;
      #|ALTER TABLE pipeline_schedule_config DROP COLUMN rule_snapshot, DROP COLUMN scan_revision, DROP COLUMN last_scan_ms;
    ),
  )
}

///|
pub async fn revert_merge_queue_schema(client : @database.DbClient) -> Unit {
  revert_pipeline_scheduling_schema(client)
  let sql =
    #|ALTER TABLE access_token ADD COLUMN last_used_at TEXT;
    #|DROP INDEX pipeline_run_merge_group_unique;
    #|ALTER TABLE pipeline_run DROP COLUMN merge_group_id;
    #|DROP TABLE merge_queue_group;
    #|DROP TABLE merge_queue_entry;
    #|ALTER TABLE branch_rule DROP COLUMN merge_queue;
    #|ALTER TABLE branch_rule DROP COLUMN queue_build_concurrency;
    #|ALTER TABLE branch_rule DROP COLUMN queue_timeout_minutes;
    #|ALTER TABLE branch_rule DROP COLUMN queue_merge_method;
    #|ALTER TABLE branch_rule DROP COLUMN queue_minimum_batch;
    #|ALTER TABLE branch_rule DROP COLUMN queue_maximum_batch;
    #|ALTER TABLE branch_rule DROP COLUMN queue_batch_wait_minutes;
    #|ALTER TABLE branch_rule DROP COLUMN queue_only_passing;
  client.batch_execute(sql)
}

///|
// Migration fixtures start on the current schema. Remove later migration data
// before setting an older version so migrations can be replayed.
pub async fn revert_mirror_branch_schema(client : @database.DbClient) -> Unit {
  client.batch_execute("ALTER TABLE access_token DROP COLUMN permission_set")
  client.batch_execute(
    "DROP INDEX IF EXISTS merge_request_merged_sha; DROP INDEX IF EXISTS merge_revision_source_sha; DROP INDEX IF EXISTS pipeline_run_commit_workflow",
  )
  revert_merge_queue_schema(client)
  client.batch_execute("ALTER TABLE repository_mirror DROP COLUMN branch")
}

///|
pub async fn with_ssh_test_db(
  f : async (@database.Database) -> Unit,
  fresh~ : Bool = false,
  connections~ : Int32 = 8,
) -> Unit {
  database_test_slot.acquire()
  defer database_test_slot.release()
  @async.with_task_group(group => {
    let pool = open_test_database(group, connections~, fresh~)
    defer pool.close()
    pool.with_client(client => {
      client.batch_execute(
        (
          #|INSERT INTO "user" (id, name_key, display_name, password_hash, is_site_admin)
          #|VALUES (1, 'alice', 'Alice', 'test', 0), (2, 'bob', 'Bob', 'test', 0),
          #|  (3, 'admin', 'Admin', 'test', 1);
          #|INSERT INTO team (id, name_key, display_name, kind)
          #|VALUES (1, 'alice', 'Alice', 'personal'), (2, 'bob', 'Bob', 'personal'),
          #|  (3, 'workshop', 'Workshop', 'org'), (4, 'squad', 'Squad', 'org');
          #|INSERT INTO team_member (team_id, user_id, role)
          #|VALUES (1, 1, 'owner'), (2, 2, 'owner'), (3, 1, 'owner'), (4, 2, 'owner');
          #|INSERT INTO repository (team_id, name, visibility)
          #|VALUES (1, 'demo', 'private'), (1, 'public', 'public');
        ),
      )
    })
    pool.with_client(client => {
      client.batch_execute(
        (
          #|SELECT setval(pg_get_serial_sequence('"user"','id'), 3);
          #|SELECT setval(pg_get_serial_sequence('team','id'), 4);
        ),
      )
    })
    f(pool)
  })
}
