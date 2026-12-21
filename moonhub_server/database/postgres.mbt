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
  pool.with_transaction(tx => {
    tx.batch_execute(
      "CREATE TABLE IF NOT EXISTS moonhub_schema (version bigint PRIMARY KEY)",
    )
    let version : Int64? = match
      tx.query_opt("SELECT version FROM moonhub_schema") {
      None => None
      Some(row) => Some(row.get_name("version"))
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
  })
  require_current_schema(pool)
}
