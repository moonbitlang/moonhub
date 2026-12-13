///|
enum Database {
  SQLite(@sqlite.SqliteDriver)
  Postgres(@pgpool.Pool)
}

///|
struct DbClient {
  database : Database
}

///|
enum DbTransaction {
  SQLiteTransaction(@sqlite.SqliteDriver)
  PostgresTransaction(@pgpool.Transaction)
}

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
fn db_params(params : Array[&DbParam]) -> Array[@moondb.Value] {
  params.map(value => value.to_db_value())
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
  match self {
    SQLite(driver) => driver.close()
    Postgres(pool) => pool.close()
  }
}

///|
pub async fn DbClient::query_all(
  self : DbClient,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> Array[DbRow] raise @moondb.DbError {
  try {
    match self.database {
      SQLite(driver) =>
        driver.query(sql, db_params(params)).map(row => { row, })
      Postgres(pool) =>
        decode_postgres_rows(
          pool.query_all(postgres_sql(sql), params=postgres_params(params)),
        )
    }
  } catch {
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
  try {
    match self.database {
      SQLite(driver) =>
        driver.execute(sql, db_params(params)).rows_affected.to_int()
      Postgres(pool) =>
        pool.execute(postgres_sql(sql), params=postgres_params(params)).to_int()
    }
  } catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
pub async fn DbClient::batch_execute(
  self : DbClient,
  sql : String,
) -> Unit raise @moondb.DbError {
  try {
    match self.database {
      SQLite(driver) => driver.exec_script(sql)
      Postgres(pool) => pool.batch_execute(sql)
    }
  } catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
pub async fn[A] DbClient::with_transaction(
  self : DbClient,
  f : async (DbTransaction) -> A,
  immediate~ : Bool = false,
) -> A {
  match self.database {
    SQLite(driver) => {
      if immediate {
        driver.exec_script("BEGIN IMMEDIATE")
      } else {
        driver.begin()
      }
      errdefer driver.rollback()
      let result = f(SQLiteTransaction(driver))
      driver.commit()
      result
    }
    Postgres(pool) =>
      match
        pool.with_transaction(transaction => {
          try {
            // Keep the ordering of read-modify-write transactions across processes.
            ignore(
              transaction.query_one("SELECT pg_advisory_xact_lock(6430126808)"),
            )
            Ok(f(PostgresTransaction(transaction)))
          } catch {
            err => Err(err)
          }
        }) {
        Ok(result) => result
        Err(err) => raise err
      }
  }
}

///|
pub async fn DbTransaction::query_all(
  self : DbTransaction,
  sql : String,
  params~ : Array[&DbParam] = [],
) -> Array[DbRow] raise @moondb.DbError {
  try {
    match self {
      SQLiteTransaction(driver) =>
        driver.query(sql, db_params(params)).map(row => { row, })
      PostgresTransaction(tx) =>
        decode_postgres_rows(
          tx.query_all(postgres_sql(sql), params=postgres_params(params)),
        )
    }
  } catch {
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
  try {
    match self {
      SQLiteTransaction(driver) =>
        driver.execute(sql, db_params(params)).rows_affected.to_int()
      PostgresTransaction(tx) =>
        tx.execute(postgres_sql(sql), params=postgres_params(params)).to_int()
    }
  } catch {
    err => raise database_operation_error(err, sql)
  }
}

///|
async fn DbTransaction::batch_execute(
  self : DbTransaction,
  sql : String,
) -> Unit {
  match self {
    SQLiteTransaction(driver) => driver.exec_script(sql)
    PostgresTransaction(tx) => tx.batch_execute(sql)
  }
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
  match self.database {
    SQLite(driver) => {
      driver.begin()
      errdefer driver.rollback()
      let result = f({ transaction: SQLiteTransaction(driver), })
      driver.commit()
      result
    }
    Postgres(pool) =>
      match
        pool.with_transaction(
          transaction => {
            Ok(f({ transaction: PostgresTransaction(transaction), })) catch {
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
