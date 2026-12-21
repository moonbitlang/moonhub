///|
struct Database {
  pool : @pgpool.Pool
  config_path : String
}

///|
struct DbTransaction(@pgpool.Transaction)

///|
// The snapshot exposes queries only; write coordination remains in with_transaction.
struct DbReadSnapshot {
  transaction : DbTransaction
}

///|
pub fn Database::close(self : Database) -> Unit {
  self.pool.close()
}

///|
pub async fn[A] Database::with_transaction(
  self : Database,
  f : async (DbTransaction) -> A,
) -> A {
  self.write_transaction(f)
}

///|
async fn[A] Database::write_transaction(
  self : Database,
  f : async (DbTransaction) -> A,
  deadline? : @pgpool.Deadline,
  record? : @pgpool.TransactionRecord,
) -> A {
  match
    self.pool.with_transaction(
      transaction => {
        try {
          // Keep the ordering of read-modify-write transactions across processes.
          ignore(
            transaction.query_one("SELECT pg_advisory_xact_lock(6430126808)"),
          )
          Ok(f(DbTransaction(transaction)))
        } catch {
          err => Err(err)
        }
      },
      deadline?,
      record?,
    ) {
    Ok(result) => result
    Err(err) => raise err
  }
}

// Borrow a query-only view of the current write transaction.

///|
pub fn DbTransaction::reader(self : DbTransaction) -> DbReadSnapshot {
  { transaction: self, }
}

///|
pub async fn[A] Database::with_read_snapshot(
  self : Database,
  f : async (DbReadSnapshot) -> A,
) -> A {
  match
    self.pool.with_transaction(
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
pub async fn Database::query_all(
  self : Database,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> Array[@pgclient.Row] {
  self.pool.query_all(sql, params~)
}

///|
pub async fn Database::query_one(
  self : Database,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> @pgclient.Row {
  self.pool.query_one(sql, params~)
}

///|
pub async fn Database::query_opt(
  self : Database,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> @pgclient.Row? {
  self.pool.query_opt(sql, params~)
}

///|
pub async fn Database::execute(
  self : Database,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> Int32 {
  self.pool.execute(sql, params~).to_int()
}

///|
pub async fn Database::batch_execute(self : Database, sql : String) -> Unit {
  self.pool.batch_execute(sql)
}

///|
pub async fn DbTransaction::query_all(
  self : DbTransaction,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> Array[@pgclient.Row] {
  self.0.query_all(sql, params~)
}

///|
pub async fn DbTransaction::query_one(
  self : DbTransaction,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> @pgclient.Row {
  self.0.query_one(sql, params~)
}

///|
pub async fn DbTransaction::query_opt(
  self : DbTransaction,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> @pgclient.Row? {
  self.0.query_opt(sql, params~)
}

///|
pub async fn DbTransaction::execute(
  self : DbTransaction,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> Int32 {
  self.0.execute(sql, params~).to_int()
}

///|
async fn DbTransaction::batch_execute(
  self : DbTransaction,
  sql : String,
) -> Unit {
  self.0.batch_execute(sql)
}

///|
pub async fn DbReadSnapshot::query_all(
  self : DbReadSnapshot,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> Array[@pgclient.Row] {
  self.transaction.0.query_all(sql, params~)
}

///|
pub async fn DbReadSnapshot::query_one(
  self : DbReadSnapshot,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> @pgclient.Row {
  self.transaction.0.query_one(sql, params~)
}

///|
pub async fn DbReadSnapshot::query_opt(
  self : DbReadSnapshot,
  sql : String,
  params~ : Array[&@pgclient.ToSql] = [],
) -> @pgclient.Row? {
  self.transaction.0.query_opt(sql, params~)
}

///|
pub fn startup_error_message(error : Error) -> String? {
  match error {
    @pgpool.Closed | @pgclient.Closed(_) =>
      Some("database connection is closed")
    @pgclient.Protocol(message)
    | @pgclient.Decode(message)
    | @pgclient.Authentication(message) => Some("database error: \{message}")
    @pgclient.Database(detail) => Some("database error: \{detail.message}")
    @pgpool.AttemptsFailed(_) => Some("database connection failed")
    _ => None
  }
}
