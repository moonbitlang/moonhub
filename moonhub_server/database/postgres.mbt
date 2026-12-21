///|
priv struct PostgresParam {
  value : @moondb.Value
}

///|
impl @pgclient.ToSql for PostgresParam with fn accepts(_, _) {
  true
}

///|
impl @pgclient.ToSql for PostgresParam with fn moonbit_type_name(_) {
  "MoonHub query parameter"
}

///|
impl @pgclient.ToSql for PostgresParam with fn format(_, _) {
  Text
}

///|
impl @pgclient.ToSql for PostgresParam with fn to_sql(self, type_, buffer) {
  let text = match self.value {
    Null => return Yes
    Text(value) => value
    Int64(value) => value.to_string()
    Bool(value) if type_.oid == 16U => value.to_string()
    Bool(value) => if value { "1" } else { "0" }
    _ => raise @moondb.TypeError("unsupported query parameter")
  }
  buffer.write_string_utf8(text[:])
  No
}

///|
fn postgres_params(params : Array[&DbParam]) -> Array[&@pgclient.ToSql] {
  params.map(param => PostgresParam::{ value: param.to_db_value(), })
}

///|
fn decode_postgres_rows(rows : Array[@pgclient.Row]) -> Array[DbRow] raise {
  let decoded = []
  for row in rows {
    let columns = []
    let values = []
    for index, column in row.columns() {
      columns.push(column.name)
      let value : @moondb.Value = match row.get_raw(index) {
        None => Null
        Some(bytes) =>
          match column.type_.oid {
            16U => Bool(row.get(index))
            20U => Int64(row.get(index))
            21U | 23U => Int64((row.get(index) : Int32).to_int64())
            1700U => Int64(decode_integral_numeric(bytes, column.format))
            17U => Blob(row.get(index))
            25U | 1042U | 1043U => Text(row.get(index))
            _ if column.format is Text => Text(@utf8.decode(bytes))
            _ =>
              raise @moondb.TypeError(
                "unsupported PostgreSQL result type: " + column.type_.name,
              )
          }
      }
      values.push(value)
    }
    decoded.push({ row: { columns, values, }, })
  }
  decoded
}

///|
fn database_operation_error(error : Error, sql : String) -> @moondb.DbError {
  match error {
    @moondb.QueryError(message) => @moondb.QueryError("\{message}; sql=\{sql}")
    @moondb.TypeError(message) => @moondb.TypeError(message)
    @moondb.ConnectError(message) => @moondb.ConnectError(message)
    @moondb.Closed => @moondb.Closed
    @moondb.Server(detail) => @moondb.Server(detail)
    @pgclient.Database(database) =>
      @moondb.Server({
        kind: database.code.map(@moondb.classify_sqlstate).unwrap_or(Database),
        sqlstate: database.code,
        code: None,
        message: "\{database.message}; sql=\{sql}",
        detail: None,
        hint: None,
        severity: database.severity,
      })
    error => @moondb.QueryError("\{error}; sql=\{sql}")
  }
}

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
  let has_team : Bool = pool.with_client(client => {
    client
    .query_one("SELECT to_regclass('team') IS NOT NULL AS has_team")
    .get_name("has_team")
  })
  if has_team {
    require_namespace_policy(pool)
  }
  let functions = @fs.read_file(
    database_asset_path("db/postgres/functions.sql"),
  ).text()
  let tables = @fs.read_file(database_asset_path("db/postgres/tables.sql")).text()
  let constraints = @fs.read_file(
    database_asset_path("db/postgres/constraints.sql"),
  ).text()
  let triggers = @fs.read_file(database_asset_path("db/postgres/triggers.sql")).text()
  let delegated_tokens = @fs.read_file(
    database_asset_path("db/migrations/069_delegated_access_tokens.sql"),
  ).text()
  let step_timing = @fs.read_file(
    database_asset_path("db/migrations/070_step_timing.sql"),
  ).text()
  let run_timing = @fs.read_file(
    database_asset_path("db/migrations/071_run_timing.sql"),
  ).text()
  let mirror_branch = @fs.read_file(
    database_asset_path("db/postgres/072_mirror_branch.sql"),
  ).text()
  let pipeline_queue_indexes = @fs.read_file(
    database_asset_path("db/migrations/073_pipeline_queue_indexes.sql"),
  ).text()
  let commit_lookup_indexes = @fs.read_file(
    database_asset_path("db/migrations/074_commit_lookup_indexes.sql"),
  ).text()
  let access_token_permission_sets = @fs.read_file(
    database_asset_path("db/postgres/075_access_token_permission_sets.sql"),
  ).text()
  let merge_queue = @fs.read_file(
    database_asset_path("db/postgres/076_merge_queue.sql"),
  ).text()
  let merge_queue_constraints = @fs.read_file(
    database_asset_path("db/postgres/076_merge_queue_constraints.sql"),
  ).text()
  let pipeline_scheduling = @fs.read_file(
    database_asset_path("db/postgres/078_pipeline_scheduling.sql"),
  ).text()
  let current_runs = @fs.read_file(
    database_asset_path("db/postgres/079_current_runs.sql"),
  ).text()
  let remove_unused_columns = @fs.read_file(
    database_asset_path("db/postgres/080_remove_unused_columns.sql"),
  ).text()
  let remove_token_usage = @fs.read_file(
    database_asset_path(
      "db/migrations/077_remove_access_token_last_used_at.sql",
    ),
  ).text()
  pool.with_client(client => {
    client.with_transaction(tx => {
      tx.batch_execute(
        "CREATE TABLE IF NOT EXISTS moonhub_schema (version bigint PRIMARY KEY)",
      )
      let current = tx.query_opt("SELECT version FROM moonhub_schema")
      if current is None {
        tx.batch_execute(functions)
        tx.batch_execute(tables)
        tx.batch_execute(constraints)
        tx.batch_execute(triggers)
        tx.batch_execute(merge_queue)
        tx.batch_execute(merge_queue_constraints)
        tx.batch_execute(pipeline_scheduling)
        tx.batch_execute(current_runs)
        ignore(
          tx.execute("INSERT INTO moonhub_schema (version) VALUES ($1)", params=[
            database_schema_version,
          ]),
        )
      } else if current is Some(row) &&
        [68L, 69L, 70L, 71L, 72L, 73L, 74L, 75L, 76L, 77L, 78L, 79L].contains(
          row.get_name("version"),
        ) {
        if (row.get_name("version") : Int64) == 68L {
          tx.batch_execute(delegated_tokens)
        }
        if (row.get_name("version") : Int64) < 70L {
          tx.batch_execute(step_timing)
        }
        if (row.get_name("version") : Int64) < 71L {
          tx.batch_execute(run_timing)
        }
        if (row.get_name("version") : Int64) < 72L {
          tx.batch_execute(mirror_branch)
        }
        if (row.get_name("version") : Int64) < 73L {
          tx.batch_execute(pipeline_queue_indexes)
        }
        if (row.get_name("version") : Int64) < 74L {
          tx.batch_execute(commit_lookup_indexes)
        }
        if (row.get_name("version") : Int64) < 75L {
          tx.batch_execute(access_token_permission_sets)
        }
        if (row.get_name("version") : Int64) < 76L {
          tx.batch_execute(merge_queue)
          tx.batch_execute(merge_queue_constraints)
        }
        if (row.get_name("version") : Int64) < 77L {
          tx.batch_execute(remove_token_usage)
        }
        if (row.get_name("version") : Int64) < 78L {
          tx.batch_execute(pipeline_scheduling)
        }
        if (row.get_name("version") : Int64) < 79L {
          tx.batch_execute(current_runs)
        }
        tx.batch_execute(remove_unused_columns)
        ignore(
          tx.execute("UPDATE moonhub_schema SET version = ?", params=[
            database_schema_version,
          ]),
        )
      }
    })
  })
  require_current_schema(pool)
}

///|
// Convert positional parameters to PostgreSQL syntax. Rewrite only tokens
// outside SQL string literals and quoted identifiers, including numbered ?N.
fn postgres_sql(sql : String) -> String {
  let output = StringBuilder()
  let mut quote : Char? = None
  let mut parameter = 0
  let chars = sql.iter().collect()
  for index = 0; index < chars.length(); {
    let char = chars[index]
    if quote is Some(delimiter) {
      output.write_char(char)
      if char == delimiter {
        if index + 1 < chars.length() && chars[index + 1] == delimiter {
          output.write_char(delimiter)
          continue index + 2
        }
        quote = None
      }
      continue index + 1
    }
    if char == '\'' || char == '"' {
      quote = Some(char)
    }
    if char != '?' {
      output.write_char(char)
      continue index + 1
    }
    let mut explicit = 0
    let mut end = index + 1
    while end < chars.length() && chars[end].is_ascii_digit() {
      explicit = explicit * 10 + chars[end].to_int() - '0'.to_int()
      end += 1
    }
    let number = if end == index + 1 { parameter + 1 } else { explicit }
    parameter = Int32::max(parameter, number)
    output.write_char('$')
    output.write_string(number.to_string())
    continue end
  }
  output.to_string()
}

///|
fn decode_integral_numeric(
  bytes : Bytes,
  format : @pgclient.WireFormat,
) -> Int64 raise {
  if format is Text {
    return @string.parse_int64(@utf8.decode(bytes))
  }
  guard bytes.length() >= 8 && (bytes.length() - 8) % 2 == 0 else {
    raise @moondb.TypeError("invalid PostgreSQL numeric result")
  }
  let digit = (index : Int32) => {
    bytes[index].to_int() * 256 + bytes[index + 1].to_int()
  }
  let count = digit(0)
  let raw_weight = digit(2)
  let weight = if raw_weight >= 32768 { raw_weight - 65536 } else { raw_weight }
  let sign = digit(4)
  guard count == (bytes.length() - 8) / 2 &&
    (sign == 0 || sign == 16384) &&
    weight <= 4 else {
    raise @moondb.TypeError("unsupported PostgreSQL numeric result")
  }
  let mut number = 0L
  for position in 0..<Int32::max(count, weight + 1) {
    let component = if position < count {
      digit(8 + position * 2).to_int64()
    } else {
      0L
    }
    if position > weight {
      guard component == 0L else {
        raise @moondb.TypeError("expected integral PostgreSQL numeric result")
      }
    } else {
      guard number <= (9223372036854775807L - component) / 10000L else {
        raise @moondb.TypeError("PostgreSQL numeric result out of Int64 range")
      }
      number = number * 10000L + component
    }
  }
  if sign == 16384 {
    -number
  } else {
    number
  }
}
