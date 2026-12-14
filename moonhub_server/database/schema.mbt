///|
pub fn[T] new_db_pool(
  config : DbConfig,
  group : @async.TaskGroup[T],
) -> Database raise @moondb.DbError {
  ignore(group)
  let driver = @sqlite.SqliteDriver::open(config.path)
  errdefer driver.close()
  let _ = driver.execute("PRAGMA foreign_keys = ON", [])
  let _ = driver.execute("PRAGMA busy_timeout = 5000", [])
  SQLite(driver)
}

///|
pub let database_schema_version : Int64 = 76L

///|
async fn database_asset_path(path : String) -> String {
  if @fs.exists(path) {
    path
  } else {
    "../" + path
  }
}

///|
let database_initialization_state : String =
  #|SELECT user_version,
  #|  EXISTS (SELECT 1 FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*') AS has_objects
  #|FROM pragma_user_version

///|
fn database_needs_initialization(state : DbRow) -> Bool raise {
  let version : Int64 = state.get_name("user_version")
  if version == database_schema_version {
    return false
  }
  guard version <= database_schema_version else {
    raise @domain.BadRequest(
      message="database schema is newer than this moonhub version",
    )
  }
  guard version == 0L || version >= 38L else {
    raise @domain.BadRequest(
      message="database schema \{version} is older than the minimum supported version 38; upgrade it to schema 38 with a historical MoonHub release first",
    )
  }
  guard version != 0L || !(state.get_name("has_objects") : Bool) else {
    raise @domain.BadRequest(
      message="database has schema version 0 but contains user-defined objects; restore a complete database or upgrade it to schema 38 with a historical MoonHub release first",
    )
  }
  true
}

///|
async fn initialize_database_schema(
  client : DbClient,
  baseline : String?,
  migrations : Array[(Int64, String)],
) -> Unit {
  client.with_transaction(
    tx => {
      // Reserve the writer before rechecking: another initializer may have
      // committed while the scripts were being read.
      let state = tx.query_one(database_initialization_state)
      if database_needs_initialization(state) {
        let version : Int64 = state.get_name("user_version")
        if version == 0L {
          guard baseline is Some(sql) else {
            raise @domain.BadRequest(
              message="database state changed during initialization; retry initialization",
            )
          }
          tx.batch_execute(sql)
        }
        // Apply only missing versions; migration 040 contains ALTER TABLE.
        // The baseline, migrations and version commit atomically.
        for
          target in [
            39L, 40L, 41L, 42L, 43L, 44L, 45L, 46L, 47L, 48L, 49L, 50L, 51L, 52L,
            53L, 54L, 55L, 56L, 57L, 58L, 59L, 60L, 61L, 62L, 63L, 64L, 65L, 66L,
            67L, 68L, 69L, 70L, 71L, 72L, 73L, 74L, 75L, 76L,
          ] {
          if version < target {
            guard migrations.iter().find_first(item => item.0 == target)
              is Some((_, sql)) else {
              raise @domain.BadRequest(
                message="database state changed during initialization; retry initialization",
              )
            }
            tx.batch_execute(sql)
          }
        }
        ignore(tx.execute("PRAGMA user_version = \{database_schema_version}"))
      }
    },
    immediate=true,
  )
}

///|
pub async fn initialize_db(pool : Database) -> Unit {
  if pool is Postgres(_) {
    initialize_postgres(pool)
    return
  }
  let state = pool.with_client(client => {
    ignore(client.execute("PRAGMA foreign_keys = ON"))
    ignore(client.execute("PRAGMA journal_mode = WAL"))
    ignore(client.execute("PRAGMA busy_timeout = 5000"))
    client.query_one(database_initialization_state)
  })
  let needs_initialization = database_needs_initialization(state)
  if (state.get_name("user_version") : Int64) > 0L {
    // Detect conflicts before migrations, so the previous release remains
    // usable for repository transfers during recovery.
    require_namespace_policy(pool)
  }
  if needs_initialization {
    let version : Int64 = state.get_name("user_version")
    let baseline = if version == 0L {
      Some(@fs.read_file(database_asset_path("db/base.sql")).text())
    } else {
      None
    }
    let migrations : Array[(Int64, String)] = []
    for
      (target, path) in [
        (39L, "db/migrations/039_blob_storage.sql"),
        (40L, "db/migrations/040_releases.sql"),
        (41L, "db/migrations/041_repository_cleanup.sql"),
        (42L, "db/migrations/042_worker_isolation.sql"),
        (43L, "db/migrations/043_provider_environments.sql"),
        (44L, "db/migrations/044_repository_transfer.sql"),
        (45L, "db/migrations/045_release_workflows.sql"),
        (46L, "db/migrations/046_windows_vm_routing.sql"),
        (47L, "db/migrations/047_disposable_asg_only.sql"),
        (48L, "db/migrations/048_macos_vm_routing.sql"),
        (49L, "db/migrations/049_runner_groups.sql"),
        (50L, "db/migrations/050_run_attempts.sql"),
        (51L, "db/migrations/051_workflow_events.sql"),
        (52L, "db/migrations/052_dynamic_scheduling.sql"),
        (53L, "db/migrations/053_reusable_workflows.sql"),
        (54L, "db/migrations/054_deployment_environments.sql"),
        (55L, "db/migrations/055_job_containers.sql"),
        (56L, "db/migrations/056_dependency_access.sql"),
        (57L, "db/migrations/057_job_api_checks.sql"),
        (58L, "db/migrations/058_job_reports.sql"),
        (59L, "db/migrations/059_workflow_run_number.sql"),
        (60L, "db/migrations/060_ssh_key_access_tokens.sql"),
        (61L, "db/migrations/061_slim_runner_routing.sql"),
        (62L, "db/migrations/062_runner_environment_preview.sql"),
        (63L, "db/migrations/063_git_access_tokens.sql"),
        (64L, "db/migrations/064_merge_comparison_refresh.sql"),
        (65L, "db/migrations/065_viewed_files.sql"),
        (66L, "db/migrations/066_team_membership_invitations.sql"),
        (67L, "db/migrations/067_registration_codes.sql"),
        (68L, "db/migrations/068_environment_history.sql"),
        (69L, "db/migrations/069_delegated_access_tokens.sql"),
        (70L, "db/migrations/070_step_timing.sql"),
        (71L, "db/migrations/071_run_timing.sql"),
        (72L, "db/migrations/072_mirror_branch.sql"),
        (73L, "db/migrations/073_pipeline_queue_indexes.sql"),
        (74L, "db/migrations/074_commit_lookup_indexes.sql"),
        (75L, "db/migrations/075_access_token_permission_sets.sql"),
        (76L, "db/migrations/076_merge_queue.sql"),
      ] {
      if version < target {
        migrations.push(
          (target, @fs.read_file(database_asset_path(path)).text()),
        )
      }
    }
    pool.with_client(client => {
      initialize_database_schema(client, baseline, migrations)
    })
  }
  require_namespace_policy(pool)
}

///|
pub async fn require_current_schema(pool : Database) -> Unit {
  let version = pool.with_client(client => {
    let sql = match pool {
      SQLite(_) => "PRAGMA user_version"
      Postgres(_) => "SELECT version AS user_version FROM moonhub_schema"
    }
    guard client.query_opt(sql) is Some(row) else {
      raise @domain.BadRequest(message="cannot read database schema version")
    }
    row.get_name("user_version")
  })
  guard (version : Int64) == database_schema_version else {
    raise @domain.BadRequest(
      message="database requires migration; start the matching web service first",
    )
  }
  require_namespace_policy(pool)
}

///|
/// Refuse an upgrade before serving or starting workers when old identities
/// collide with system mounts. Preserve data for the documented offline recovery.
async fn require_namespace_policy(pool : Database) -> Unit {
  pool.with_client(client => {
    let rows = client.query_all(
      (
        #|SELECT name_key FROM team
        #|UNION SELECT name_key FROM "user"
        #|UNION SELECT name_key FROM invitation
        #|WHERE status = 'sent' AND expires_at > datetime('now')
      ),
    )
    let conflicts : Array[String] = []
    for row in rows {
      let name : String = row.get_name("name_key")
      if @domain.reserved_namespace(name) {
        conflicts.push(name)
      }
    }
    guard conflicts.is_empty() else {
      raise @domain.BadRequest(
        message="reserved namespace conflicts: " +
          conflicts.join(", ") +
          "; stop MoonHub and follow docs/api.md#reserved-namespace-recovery before upgrading",
      )
    }
  })
}
