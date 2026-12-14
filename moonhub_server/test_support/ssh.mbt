///|
pub let test_ssh_public_key : String = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB"

///|
// Bcrypt is synchronous; unrelated fixtures must not consume a Git lock's
// deadline while its holder is waiting for a subprocess. Tests still exercise
// concurrent requests and workers inside each fixture.
pub let database_test_slot : @async.Semaphore = @async.Semaphore(1)

///|
pub fn postgres_test_configured() -> Bool {
  @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(path) &&
  !path.is_empty()
}

///|
pub async fn assert_foreign_keys_valid(pool : @database.Database) -> Unit {
  let sql = if postgres_test_configured() {
    "SELECT conname FROM pg_constraint WHERE contype='f' AND connamespace=current_schema()::regnamespace AND NOT convalidated"
  } else {
    "PRAGMA foreign_key_check"
  }
  pool.with_client(client => assert_true(client.query_all(sql).is_empty()))
}

///|
pub async fn revert_merge_queue_schema(
  client : @database.DbClient,
  postgres~ : Bool = postgres_test_configured(),
) -> Unit {
  if !postgres {
    let baseline = @fs.read_file("../db/base.sql").text() catch {
      _ => @fs.read_file("db/base.sql").text()
    }
    let (_, trigger) = baseline
      .split_once("CREATE TRIGGER webhook_merge_push")
      .unwrap()
    let (trigger, _) = trigger.split_once("\n\n").unwrap()
    client.batch_execute(
      "DROP TRIGGER webhook_merge_push; CREATE TRIGGER webhook_merge_push" +
      trigger.to_owned(),
    )
  }
  let sql =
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
pub async fn revert_mirror_branch_schema(
  client : @database.DbClient,
  postgres~ : Bool = postgres_test_configured(),
) -> Unit {
  client.batch_execute("ALTER TABLE access_token DROP COLUMN permission_set")
  client.batch_execute(
    "DROP INDEX IF EXISTS merge_request_merged_sha; DROP INDEX IF EXISTS merge_revision_source_sha; DROP INDEX IF EXISTS pipeline_run_commit_workflow",
  )
  revert_merge_queue_schema(client, postgres~)
  if !postgres {
    client.batch_execute(
      "DROP TRIGGER mirror_ref_ready; DROP TRIGGER mirror_merge_push;",
    )
  }
  client.batch_execute("ALTER TABLE repository_mirror DROP COLUMN branch")
}

///|
pub async fn with_ssh_test_db(
  f : async (@database.Database) -> Unit,
  persistent~ : Bool = false,
  connections~ : Int32 = 8,
) -> Unit {
  let temporary = if persistent {
    Some(@fs.tmpdir(prefix="moonhub-db-test-"))
  } else {
    None
  }
  defer (if temporary is Some(path) { @fs.rmdir(path, recursive=true) })
  database_test_slot.acquire()
  defer database_test_slot.release()
  @async.with_task_group(group => {
    let config : @database.DbConfig = {
      path: temporary.map(dir => dir + "/test.db").unwrap_or(":memory:"),
    }
    let mut cleanup : (@database.Database, String)? = None
    defer @async.protect_from_cancel(() => {
      if cleanup is Some((admin, schema)) {
        defer admin.close()
        admin.with_client(client => {
          client.batch_execute("DROP SCHEMA " + schema + " CASCADE")
        })
      }
    })
    let pool = match @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") {
      Some(path) if !path.is_empty() => {
        let admin = @database.open_configured_database(
          group,
          config,
          postgres_config=path,
        )
        let schema : String = admin.with_client(client => {
          client
          .query_one(
            "SELECT 'test_' || replace(gen_random_uuid()::text, '-', '') AS schema",
          )
          .get_name("schema")
        })
        admin.with_client(client => {
          client.batch_execute("CREATE SCHEMA " + schema)
        })
        cleanup = Some((admin, schema))
        @database.open_configured_database(
          group,
          config,
          schema~,
          connections~,
          postgres_config=path,
        )
      }
      _ => @database.new_db_pool(config, group)
    }
    defer pool.close()
    @database.initialize_db(pool)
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
    if cleanup is Some(_) {
      pool.with_client(client => {
        client.batch_execute(
          (
            #|SELECT setval(pg_get_serial_sequence('"user"','id'), 3);
            #|SELECT setval(pg_get_serial_sequence('team','id'), 4);
          ),
        )
      })
    }
    f(pool)
  })
}
