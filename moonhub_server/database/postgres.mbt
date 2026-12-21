///|
async fn[G] open_postgres(
  group : @async.TaskGroup[G],
  host~ : String,
  port~ : Int32,
  user~ : String,
  database~ : String,
  password? : String,
  root_certificate? : String,
  use_tls~ : Bool = true,
  connections~ : Int32 = 8,
  schema? : String,
) -> @pgpool.Pool {
  let config = @pgpool.Config(
    [@pgpool.ConnectionTarget(host~, port~)],
    user~,
    dbname=database,
    password?,
    ssl_mode=if use_tls { VerifyFull } else { Disable },
    ssl_root_cert?=root_certificate,
    application_name="moonhub",
    options?=schema.map(schema => "-c search_path=" + schema),
    pool=@pgpool.PoolConfig(
      connections,
      timeouts=@pgpool.Timeouts(wait_ms=Some(5000), create_ms=Some(5000)),
    ),
  )
  let (pool, executor) = @pgpool.Pool::create(config)
  group.spawn_bg(() => executor.run(), no_wait=true)
  errdefer pool.close()
  pool.check_connection()
  pool
}

///|
#derive(FromJson)
priv struct PostgresConfig {
  host : String
  user : String
  database : String
  port : Int32?
  tls : Bool?
  password : @v1.Nullable[String]?
  root_certificate : @v1.Nullable[String]?
  schema : String?
}

///|
pub async fn[G] open_configured_database(
  group : @async.TaskGroup[G],
  connections~ : Int32 = 8,
  postgres_config~ : String = @env.get_env_var("MOONHUB_POSTGRES_CONFIG").unwrap_or(
    "",
  ),
) -> Database {
  guard !postgres_config.is_empty() else {
    raise @domain.BadRequest(message="MOONHUB_POSTGRES_CONFIG is required")
  }
  let path = @fs.realpath(postgres_config)
  let value = @json.parse(@fs.read_file(path).text())
  guard value is Object(_) else {
    raise @domain.BadRequest(
      message="expected a PostgreSQL configuration object",
    )
  }
  let config : PostgresConfig = @json.from_json(value)
  if config.schema is Some(name) {
    guard name.length() > 0 &&
      !name.iter().next().unwrap().is_ascii_digit() &&
      name.length() <= 63 &&
      name
      .iter()
      .all(c => c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_') else {
      raise @domain.BadRequest(message="invalid PostgreSQL schema name")
    }
  }
  let pool = open_postgres(
    group,
    host=config.host,
    port=config.port.unwrap_or(5432),
    user=config.user,
    database=config.database,
    password?=config.password.unwrap_or(@v1.Nullable(None)).0,
    root_certificate?=config.root_certificate.unwrap_or(@v1.Nullable(None)).0,
    use_tls=config.tls.unwrap_or(true),
    connections~,
    schema?=config.schema,
  )
  { pool, config_path: path, }
}

///|
pub async fn initialize_db(pool : Database) -> Unit {
  initialize_schema(pool, @pgpool.TransactionRecord(), false)
}

///|
pub async fn migrate_only() -> Int32 {
  let started = @async.now()
  let record = @pgpool.TransactionRecord()
  println("migration starting target=81")
  try {
    @async.with_task_group(group => {
      let db = open_configured_database(group, connections=1)
      defer db.close()
      initialize_schema(db, record, true)
    })
    println("migration verified schema=81 elapsed_ms=\{@async.now() - started}")
    0
  } catch {
    _ => {
      let (status, code) = match record.status() {
        RolledBack => ("rolled-back", 80)
        Committed => ("committed", 81)
        _ => ("unknown", 1)
      }
      println(
        "migration failed outcome=\{status} elapsed_ms=\{@async.now() - started}",
      )
      code
    }
  }
}

///|
async fn initialize_schema(
  pool : Database,
  record : @pgpool.TransactionRecord,
  verbose : Bool,
) -> Unit {
  let raw = @env.get_env_var("MOONHUB_MIGRATION_TIMEOUT_SECONDS").unwrap_or(
    "1800",
  )
  let seconds = @string.parse_int(raw)
  guard seconds > 0 && seconds <= 2147483 && seconds.to_string() == raw else {
    raise @domain.BadRequest(message="invalid migration timeout")
  }
  let deadline = @pgpool.Deadline::after_ms(seconds * 1000)
  pool.write_transaction(
    tx => {
      tx.batch_execute(
        "CREATE TABLE IF NOT EXISTS moonhub_schema (version bigint PRIMARY KEY)",
      )
      let version : Int64? = match
        tx.query_opt("SELECT version FROM moonhub_schema") {
        None => None
        Some(row) => Some(row.get_name("version"))
      }
      if verbose {
        println(
          "migration source=\{version.unwrap_or(0L)} timeout_seconds=\{seconds}",
        )
      }
      match version {
        Some(81L) => ()
        None | Some(80L) => {
          if version is Some(_) {
            require_namespace_policy(tx.reader())
          }
          let file = if version is None {
            "db/postgres/schema.sql"
          } else {
            "db/postgres/081_native.sql"
          }
          tx.batch_execute(@fs.read_file(database_asset_path(file)).text())
          tx.batch_execute(
            @fs.read_file(database_asset_path("db/postgres/objects.sql")).text(),
          )
          if version is Some(80L) {
            if verbose {
              println("migration analyzing converted columns")
            }
            tx.batch_execute(
              (
                #|ANALYZE attachment (claimed);
                #|ANALYZE branch_required_check (whole_workflow);
                #|ANALYZE branch_rule (allow_self_approval, merge_queue, queue_only_passing);
                #|ANALYZE invitation (is_site_admin);
                #|ANALYZE merge_check (automatic);
                #|ANALYZE merge_discussion;
                #|ANALYZE merge_queue_entry (active, batch_last);
                #|ANALYZE merge_queue_group (ref_cleaned);
                #|ANALYZE merge_request (draft, workflow_event_pending);
                #|ANALYZE merge_review_request (pending);
                #|ANALYZE notification_preferences (email_enabled);
                #|ANALYZE notification_subscription (subscribed);
                #|ANALYZE pipeline_call_expansion (cancel_requested);
                #|ANALYZE pipeline_concurrency_slot (admitted);
                #|ANALYZE pipeline_job (allow_failure, matrix_fail_fast, requires_containers);
                #|ANALYZE pipeline_provider_environment (is_default);
                #|ANALYZE pipeline_provider (paused, revoked);
                #|ANALYZE pipeline_run (cancel_requested);
                #|ANALYZE pipeline_schedule_config (enabled);
                #|ANALYZE pipeline_worker (draining);
                #|ANALYZE repository_deploy_key (write_access);
                #|ANALYZE repository_mirror (active, force_push, prune);
                #|ANALYZE repository (pipeline_push_enabled, ready);
                #|ANALYZE repository_release (deleted, draft, prerelease);
                #|ANALYZE repository_webhook (active);
                #|ANALYZE "user" (is_site_admin);
              ),
            )
          }
          ignore(
            tx.execute(
              if version is None {
                "INSERT INTO moonhub_schema VALUES ($1)"
              } else {
                "UPDATE moonhub_schema SET version=$1"
              },
              params=[database_schema_version],
            ),
          )
        }
        _ =>
          raise @domain.BadRequest(
            message="unsupported database version; upgrade older databases with the schema 80 release first",
          )
      }
    },
    deadline~,
    record~,
  )
  require_current_schema(pool)
}
