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
    // MoonHub keeps all locks and SET overrides strictly transaction-scoped
    // (SET LOCAL / pg_advisory_xact_lock*), so preserving sessions avoids
    // per-query active health checks and DISCARD ALL while retaining prepared
    // statement caches across checkouts.
    pool=@pgpool.PoolConfig(
      connections,
      timeouts=@pgpool.Timeouts(wait_ms=Some(5000), create_ms=Some(5000)),
      queue_mode=@pgpool.QueueMode::lifo(),
      health_check=Passive,
      reset_policy=PreserveSession,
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
  let create_schema_version_sql =
    // language = SQL
    #|CREATE TABLE IF NOT EXISTS moonhub_schema (version bigint PRIMARY KEY)
  let budget =
    // language = SQL
    #|SET LOCAL lock_timeout = '2min'
  let insert_moonhub_schema_sql =
    // language = SQL
    #|INSERT INTO moonhub_schema
    #|VALUES ($1)
  let upgrade_sql =
    // language = SQL
    #|UPDATE moonhub_schema SET version = $1 WHERE version = $2
  let counts = pool.with_transaction(tx => {
    tx.batch_execute(budget)
    tx.lock(SchemaInit)
    tx.batch_execute(create_schema_version_sql)
    match tx.query_opt(select_moonhub_schema_sql) {
      Some(row) => {
        let version : Int64 = row.get_name("version")
        if version == 84L || version == 85L {
          let counts = tx.query_one(
            @fs.read_file(
              database_asset_path("db/postgres/preflight-85-to-86.sql"),
            ).text(),
          )
          let outputs : Int64 = counts.get_name("pipeline_job_output")
          let latest : Int64 = counts.get_name("repository_release_latest")
          guard outputs == 0L && latest == 0L else {
            raise @domain.BadRequest(
              message="Schema \{version} ownership errors: pipeline_job_output=\{outputs}, repository_release_latest=\{latest}",
            )
          }
          if version == 84L {
            tx.batch_execute(
              @fs.read_file(
                database_asset_path("db/postgres/migrate-84-to-85.sql"),
              ).text(),
            )
          }
          tx.batch_execute(
            @fs.read_file(
              database_asset_path("db/postgres/migrate-85-to-86.sql"),
            ).text(),
          )
        }
        if version == 84L || version == 85L || version == 86L {
          tx.batch_execute(
            @fs.read_file(
              database_asset_path("db/postgres/migrate-86-to-87.sql"),
            ).text(),
          )
          let counts = tx.query_one(
            @fs.read_file(
              database_asset_path("db/postgres/backfill-merge-actors.sql"),
            ).text(),
          )
          let attributed : Int64 = counts.get_name("attributed")
          let unknown : Int64 = counts.get_name("unknown")
          guard tx.execute(upgrade_sql, params=[
              database_schema_version, version,
            ]) ==
            1 else {
            raise @domain.BadRequest(
              message="schema version changed during migration",
            )
          }
          return Some((attributed, unknown))
        } else if version != database_schema_version {
          raise @domain.BadRequest(message="unsupported database version")
        }
      }
      None => {
        for
          file in [
            "db/postgres/schema.sql", "db/postgres/time.sql", "db/postgres/objects.sql",
          ] {
          tx.batch_execute(@fs.read_file(database_asset_path(file)).text())
        }
        ignore(
          tx.execute(insert_moonhub_schema_sql, params=[database_schema_version]),
        )
      }
    }
    None
  })
  if counts is Some((attributed, unknown)) {
    println(
      "Schema 87 merge attribution: attributed=\{attributed}, unknown=\{unknown}",
    )
  }
  require_current_schema(pool)
}
