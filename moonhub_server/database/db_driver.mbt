///|
struct Database {
  pool : @pgpool.Pool
  config_path : String
}

///|
struct DbClient {
  database : Database
}

///|
struct DbTransaction(@pgpool.Transaction)

///|
// The snapshot exposes queries only; write coordination remains in with_transaction.
struct DbReadSnapshot {
  transaction : DbTransaction
}

///|
struct DbRow {
  row : @moondb.Row
}

///|
pub trait DbParam {
  fn to_db_value(Self) -> @moondb.Value
}

///|
pub impl DbParam for String with fn to_db_value(self) {
  @moondb.Text(self)
}

///|
pub impl DbParam for Int64 with fn to_db_value(self) {
  @moondb.Int64(self)
}

///|
pub impl DbParam for Bool with fn to_db_value(self) {
  @moondb.Bool(self)
}

///|
pub trait DbFromValue {
  fn from_db_value(@moondb.Value) -> Self raise @moondb.DbError
}

///|
pub impl DbFromValue for String with fn from_db_value(value) {
  match value {
    @moondb.Text(value) => value
    _ => raise @moondb.TypeError("expected text value")
  }
}

///|
pub impl DbFromValue for Int64 with fn from_db_value(value) {
  match value {
    @moondb.Int(value) => value.to_int64()
    @moondb.Int64(value) => value
    _ => raise @moondb.TypeError("expected integer value")
  }
}

///|
pub impl DbFromValue for Bool with fn from_db_value(value) {
  match value {
    @moondb.Bool(value) => value
    @moondb.Int(value) => value != 0
    @moondb.Int64(value) => value != 0L
    _ => raise @moondb.TypeError("expected boolean value")
  }
}

///|
pub impl[T : DbFromValue] DbFromValue for T? with fn from_db_value(value) {
  match value {
    @moondb.Null => None
    value => Some(DbFromValue::from_db_value(value))
  }
}

///|
pub fn[T : DbFromValue] DbRow::get_name(
  self : DbRow,
  name : String,
) -> T raise @moondb.DbError {
  guard self.row.by_name(name) is Some(value) else {
    raise @moondb.QueryError("no such column: " + name)
  }
  DbFromValue::from_db_value(value)
}

///|
pub async fn[A] Database::with_client(
  self : Database,
  f : async (DbClient) -> A,
) -> A {
  f({ database: self, })
}

///|
pub fn Database::close(self : Database) -> Unit {
  self.pool.close()
}

///|
pub async fn DbClient::query_all(
  self : DbClient,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> Array[DbRow] raise @moondb.DbError {
  decode_postgres_rows(
    self.database.pool.query_all(
      postgres_sql(sql),
      params=postgres_params(params),
    ),
  ) catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
pub async fn DbClient::query_opt(
  self : DbClient,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> DbRow? raise @moondb.DbError {
  let rows = self.query_all(sql, params~)
  guard rows.length() <= 1 else {
    raise @moondb.QueryError(
      "expected zero or one row, got \{rows.length().to_string()}",
    )
  }
  if rows.is_empty() {
    None
  } else {
    Some(rows[0])
  }
}

///|
pub async fn DbClient::execute(
  self : DbClient,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> Int32 raise @moondb.DbError {
  self.database.pool
  .execute(postgres_sql(sql), params=postgres_params(params))
  .to_int() catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
pub async fn DbClient::batch_execute(
  self : DbClient,
  sql : String,
) -> Unit raise @moondb.DbError {
  self.database.pool.batch_execute(sql) catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
pub async fn[A] DbClient::with_transaction(
  self : DbClient,
  f : async (DbTransaction) -> A,
) -> A {
  match
    self.database.pool.with_transaction(transaction => {
      try {
        // Keep the ordering of read-modify-write transactions across processes.
        ignore(
          transaction.query_one("SELECT pg_advisory_xact_lock(6430126808)"),
        )
        Ok(f(DbTransaction(transaction)))
      } catch {
        err => Err(err)
      }
    }) {
    Ok(result) => result
    Err(err) => raise err
  }
}

///|
pub async fn DbTransaction::query_all(
  self : DbTransaction,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> Array[DbRow] raise @moondb.DbError {
  decode_postgres_rows(
    self.0.query_all(postgres_sql(sql), params=postgres_params(params)),
  ) catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
pub async fn DbTransaction::query_one(
  self : DbTransaction,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> DbRow raise @moondb.DbError {
  let rows = self.query_all(sql, params~)
  guard rows.length() == 1 else {
    raise @moondb.QueryError(
      "expected exactly one row, got \{rows.length().to_string()}",
    )
  }
  rows[0]
}

///|
pub async fn DbTransaction::query_opt(
  self : DbTransaction,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> DbRow? raise @moondb.DbError {
  let rows = self.query_all(sql, params~)
  guard rows.length() <= 1 else {
    raise @moondb.QueryError(
      "expected zero or one row, got \{rows.length().to_string()}",
    )
  }
  if rows.is_empty() {
    None
  } else {
    Some(rows[0])
  }
}

///|
pub async fn DbTransaction::execute(
  self : DbTransaction,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> Int32 raise @moondb.DbError {
  self.0.execute(postgres_sql(sql), params=postgres_params(params)).to_int() catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
async fn DbTransaction::batch_execute(
  self : DbTransaction,
  sql : String,
) -> Unit {
  self.0.batch_execute(sql)
}

///|
// Borrow a query-only view of the current write transaction.
pub fn DbTransaction::reader(self : DbTransaction) -> DbReadSnapshot {
  { transaction: self, }
}

///|
pub async fn[A] DbClient::with_read_snapshot(
  self : DbClient,
  f : async (DbReadSnapshot) -> A,
) -> A {
  match
    self.database.pool.with_transaction(
      transaction => {
        Ok(f({ transaction: DbTransaction(transaction), })) catch {
          err => Err(err)
        }
      },
      options=@pgpool.TransactionOptions(
        isolation_level=RepeatableRead,
        read_only=true,
      ),
    ) {
    Ok(result) => result
    Err(err) => raise err
  }
}

///|
pub async fn DbReadSnapshot::query_all(
  self : DbReadSnapshot,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> Array[DbRow] raise @moondb.DbError {
  self.transaction.query_all(sql, params~)
}

///|
pub async fn DbReadSnapshot::query_one(
  self : DbReadSnapshot,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> DbRow raise @moondb.DbError {
  self.transaction.query_one(sql, params~)
}

///|
pub async fn DbReadSnapshot::query_opt(
  self : DbReadSnapshot,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> DbRow? raise @moondb.DbError {
  self.transaction.query_opt(sql, params~)
}

///|
pub impl[Tag] DbParam for @ids.Id[Tag] with fn to_db_value(self) {
  @moondb.Int64(self.0)
}

///|
pub impl[Tag] DbFromValue for @ids.Id[Tag] with fn from_db_value(value) {
  let n : Int64 = DbFromValue::from_db_value(value)
  @ids.Id::new(n) catch {
    _ => raise @moondb.TypeError("expected positive Id")
  }
}

///|
pub impl[Tag] DbParam for @ids.Version[Tag] with fn to_db_value(self) {
  @moondb.Int64(self.0)
}

///|
pub impl[Tag] DbFromValue for @ids.Version[Tag] with fn from_db_value(value) {
  let n : Int64 = DbFromValue::from_db_value(value)
  @ids.Version::new(n) catch {
    _ => raise @moondb.TypeError("expected positive Version")
  }
}

///|
pub impl[T : DbParam] DbParam for T? with fn to_db_value(self) {
  match self {
    None => @moondb.Null
    Some(value) => DbParam::to_db_value(value)
  }
}

///|
pub fn startup_error_message(error : Error) -> String? {
  match error {
    @moondb.ConnectError(message)
    | @moondb.QueryError(message)
    | @moondb.TypeError(message) => Some("database error: \{message}")
    @moondb.Closed => Some("database connection is closed")
    _ => None
  }
}
