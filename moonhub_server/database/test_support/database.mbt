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
  admin : @database.Database,
  config : Map[String, Json],
  dir : String,
) -> Unit {
  let budget =
    // language = SQL
    #|SET LOCAL lock_timeout='2min'
  let ready =
    // language = SQL
    #|SELECT datallowconn
    #|FROM pg_database
    #|WHERE datname = 'moonhub_fixture'
  let create_moonhub_fixture_sql =
    // language = SQL
    #|CREATE DATABASE moonhub_fixture TEMPLATE template0
  let drop_moonhub_fixture_sql =
    // language = SQL
    #|DROP DATABASE moonhub_fixture
    #|WITH (FORCE)
  let alter_moonhub_fixture_sql =
    // language = SQL
    #|ALTER DATABASE moonhub_fixture ALLOW_CONNECTIONS false
  let insert_fixture_times_sql =
    // language = SQL
    #|INSERT INTO fixture_times (scenario, elapsed_ms)
    #|VALUES ('Template initialization', $1)
  if admin.query_opt(ready) is Some(row) &&
    !(row.get_name("datallowconn") : Bool) {
    return
  }
  admin.with_transaction(tx => {
    ignore(tx.execute(budget))
    tx.lock(FixtureTemplate)
    if tx.query_opt(ready) is Some(row) {
      guard !(row.get_name("datallowconn") : Bool) else {
        fail("unexpected unsealed fixture database")
      }
      return
    }
    let started = @env.now()
    admin.batch_execute(create_moonhub_fixture_sql)
    errdefer @async.protect_from_cancel(() => {
      admin.batch_execute(drop_moonhub_fixture_sql)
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
    admin.batch_execute(alter_moonhub_fixture_sql)
    if @env.get_env_var("MOONHUB_TEST_POSTGRES_CONTAINER") is Some(_) {
      ignore(
        admin.execute(insert_fixture_times_sql, params=[
          (@env.now() - started).reinterpret_as_int64(),
        ]),
      )
    }
  })
}

///|
/// The private config follows child Git hooks and reopened connections.
/// Raw configs default to empty namespaces for schema tests.
pub async fn[G] test_database_config(
  group : @async.TaskGroup[G],
  initialized~ : Bool = false,
) -> String {
  let generate_name_sql =
    // language = SQL
    #|SELECT 'test_' || replace(gen_random_uuid()::text, '-', '') AS name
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
  let name : String = {
    let name : String = admin.query_one(generate_name_sql).get_name("name")
    // Never register a DROP for a failed CREATE. Shield the gap between the
    // server acknowledging creation and registering cleanup on the task group.
    @async.protect_from_cancel(() => {
      if clone_databases {
        let template = if initialized {
          ensure_template(admin, config, dir)
          "moonhub_fixture"
        } else {
          "template0"
        }
        let create_database_sql =
          // language = SQL
          $|CREATE DATABASE \{name} TEMPLATE \{template}
        admin.batch_execute(create_database_sql)
      } else {
        let create_schema_sql =
          // language = SQL
          $|CREATE SCHEMA \{name}
        admin.batch_execute(create_schema_sql)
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
            if clone_databases {
              let drop_database_sql =
                // language = SQL
                $|DROP DATABASE \{name}
                #|WITH (FORCE)
              db.batch_execute(drop_database_sql)
            } else {
              let drop_schema_sql =
                // language = SQL
                $|DROP SCHEMA \{name} CASCADE
              db.batch_execute(drop_schema_sql)
            }
          })
        })
      })
    })
    name
  }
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
pub async fn install_legacy_schema(pool : @database.Database) -> Unit {
  let marker =
    // language = SQL
    #|CREATE TABLE moonhub_schema(version BIGINT PRIMARY KEY);
    #|INSERT INTO moonhub_schema VALUES(87)
  pool.batch_execute(marker)
  for name in ["schema", "time", "objects"] {
    let file = "db/postgres/" + name + ".sql"
    let path = if @fs.exists(file) { file } else { "../" + file }
    pool.batch_execute(@fs.read_file(path).text())
  }
}

///|
pub async fn with_ssh_test_db(
  legacy~ : Bool = false,
  f : async (@database.Database) -> Unit,
  fresh~ : Bool = false,
  connections~ : Int32 = 8,
) -> Unit {
  let legacy_insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash, is_site_admin)
    #|VALUES
    #|  (1, 'alice', 'Alice', 'test', FALSE),
    #|  (2, 'bob', 'Bob', 'test', FALSE),
    #|  (3, 'admin', 'Admin', 'test', TRUE);
    #|
    #|INSERT INTO team (id, name_key, display_name, kind)
    #|VALUES
    #|  (1, 'alice', 'Alice', 'personal'),
    #|  (2, 'bob', 'Bob', 'personal'),
    #|  (3, 'workshop', 'Workshop', 'org'),
    #|  (4, 'squad', 'Squad', 'org');
    #|
    #|INSERT INTO team_member (team_id, user_id, role)
    #|VALUES (1, 1, 'owner'),
    #|  (2, 2, 'owner'),
    #|  (3, 1, 'owner'),
    #|  (4, 2, 'owner');
    #|
    #|INSERT INTO repository (team_id, name, visibility)
    #|VALUES (1, 'demo', 'private'),
    #|  (1, 'public', 'public');
  let legacy_reset_sequences_sql =
    // language = SQL
    #|SELECT setval(pg_get_serial_sequence('"user"', 'id'), 3);
    #|
    #|SELECT setval(pg_get_serial_sequence('team', 'id'), 4);
  let insert_user_sql =
    // language = SQL
    #|INSERT INTO "user" (id, name_key, display_name, password_hash, is_site_admin)
    #|VALUES
    #|  (1, 'alice', 'Alice', 'test', FALSE),
    #|  (2, 'bob', 'Bob', 'test', FALSE),
    #|  (3, 'admin', 'Admin', 'test', TRUE);
    #|
    #|INSERT INTO organization (id, name_key, display_name, default_repo_permission)
    #|VALUES
    #|  (3, 'workshop', 'Workshop', 'write'),
    #|  (4, 'squad', 'Squad', 'write');
    #|
    #|INSERT INTO namespace (id, name_key, kind, user_id, organization_id)
    #|VALUES
    #|  (1, 'alice', 'user', 1, NULL),
    #|  (2, 'bob', 'user', 2, NULL),
    #|  (3, 'workshop', 'organization', NULL, 3),
    #|  (4, 'squad', 'organization', NULL, 4);
    #|
    #|INSERT INTO organization_member (organization_id, user_id, role)
    #|VALUES
    #|  (3, 1, 'owner'),
    #|  (4, 2, 'owner');
    #|
    #|INSERT INTO repository (namespace_id, name, visibility)
    #|VALUES (1, 'demo', 'private'),
    #|  (1, 'public', 'public');
  let reset_sequences_sql =
    // language = SQL
    #|SELECT setval(pg_get_serial_sequence('"user"', 'id'), 3);
    #|
    #|SELECT setval(pg_get_serial_sequence('organization', 'id'), 4);
    #|
    #|SELECT setval(pg_get_serial_sequence('namespace', 'id'), 4);
  database_test_slot.acquire()
  defer database_test_slot.release()
  @async.with_task_group(group => {
    let pool = if legacy {
      @database.open_configured_database(
        group,
        connections~,
        postgres_config=test_database_config(group),
      )
    } else {
      open_test_database(group, connections~, fresh~)
    }
    defer pool.close()
    if legacy {
      install_legacy_schema(pool)
      pool.batch_execute(legacy_insert_user_sql)
      pool.batch_execute(legacy_reset_sequences_sql)
    } else {
      pool.batch_execute(insert_user_sql)
      pool.batch_execute(reset_sequences_sql)
    }
    f(pool)
  })
}

///|
// These database-only fixtures have no Git candidates. Exercise the same
// identity and digest checks as an offline export with an empty candidate list.
pub async fn fixture_pr_evidence(pool : @database.Database) -> String {
  let dir = if @fs.exists("db/postgres") {
    "db/postgres/"
  } else {
    "../db/postgres/"
  }
  let sql = @fs.read_file(dir + "preflight-87-to-88.sql").text()
  guard sql.split_once("-- BEGIN FROZEN INVENTORY") is Some((_, rest)) &&
    rest.split_once("-- END FROZEN INVENTORY") is Some((rows, _)) else {
    fail("missing inventory SQL")
  }
  let query = "WITH pr_inventory AS (" +
    rows.trim().trim_end(chars=";").to_owned() +
    ") " +
    @fs.read_file(dir + "pr-inventory-identity.sql").text()
  let identity : String = pool.query_one(query).get_name("identity")
  guard @json.parse(identity) is Object(fields) else {
    fail("invalid inventory")
  }
  fields["candidates"] = Json::array([])
  Json::object(fields).stringify()
}
