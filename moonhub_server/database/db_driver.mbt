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
  self.write(f, false)
}

///|
/// Only for callbacks whose entire effect rolls back with the transaction.
pub async fn[A] Database::with_retryable_transaction(
  self : Database,
  f : async (DbTransaction) -> A,
) -> A {
  self.write(f, true)
}

///|
#derive(Eq)
pub(all) enum WriteFailure {
  LockTimeout
  Deadlock
  Serialization
  UniqueConflict
  Other
}

///|
pub fn write_failure(err : Error) -> WriteFailure {
  match err {
    @pgclient.Database(detail) =>
      match detail.code {
        Some("55P03") => LockTimeout
        Some("40P01") => Deadlock
        Some("40001") => Serialization
        Some("23505") => UniqueConflict
        _ => Other
      }
    _ => Other
  }
}

///|
async fn[A] Database::write(
  self : Database,
  f : async (DbTransaction) -> A,
  retry : Bool,
) -> A {
  let sql =
    // language = SQL
    #|SET LOCAL lock_timeout = '5s'
  for attempt = 1; ; attempt = attempt + 1 {
    let record = @pgpool.TransactionRecord()
    let result = self.pool.with_transaction(
      transaction => {
        try {
          transaction.batch_execute(sql)
          Ok(f(DbTransaction(transaction)))
        } catch {
          err => Err(err)
        }
      },
      options=@pgpool.TransactionOptions(isolation_level=ReadCommitted),
      record~,
    )
    match result {
      Ok(value) => return value
      Err(err) => {
        guard retry &&
          attempt < 3 &&
          record.status() is RolledBack &&
          write_failure(err) is (Deadlock | Serialization) else {
          raise err
        }
        @async.sleep(5 * attempt + @random.int32(limit=12))
      }
    }
  }
}

///|
#derive(Eq, Compare, ToJson)
pub(all) enum Resource {
  SchemaInit
  FixtureTemplate
  Namespace(String)
  Fingerprint(String)
  RepositoryName(String)
  ProviderSet
  RunnerCredential(String)
  RunnerGroupSet
  PipelineConfig(Int64)
  Schedule(Int64)
  Branch(Int64, String)
  HookSet(Int64)
  AccessTokenQuota(Int64)
  ArtifactQuota(Int64)
  CacheQuota(Int64)
}

///|
async fn DbTransaction::acquire(
  self : DbTransaction,
  resource : Resource,
  shared : Bool,
  wait : Bool,
) -> Bool {
  let sql =
    // language = SQL
    #|WITH resource AS (SELECT hashtextextended(current_schema() || ':' || $1::text, 0) AS k)
    #|SELECT CASE WHEN $2 THEN
    #|  CASE WHEN $3 THEN pg_advisory_xact_lock_shared(k) IS NOT NULL
    #|       ELSE pg_advisory_xact_lock(k) IS NOT NULL END
    #|  WHEN $3 THEN pg_try_advisory_xact_lock_shared(k)
    #|  ELSE pg_try_advisory_xact_lock(k) END AS acquired FROM resource
  // Deployment scripts run inside either version of the Web image.
  let key = match resource {
    ProviderSet => "provider-set"
    _ => ToJson::to_json(resource).stringify()
  }
  self.query_one(sql, params=[key, wait, shared]).get_name("acquired")
}

///|
pub async fn DbTransaction::lock(
  self : DbTransaction,
  resource : Resource,
  shared~ : Bool = false,
) -> Unit {
  ignore(self.acquire(resource, shared, true))
}

///|
pub async fn DbTransaction::try_lock(
  self : DbTransaction,
  resource : Resource,
  shared~ : Bool = false,
) -> Bool {
  self.acquire(resource, shared, false)
}

///|
pub async fn DbTransaction::lock_all(
  self : DbTransaction,
  exclusive~ : Array[Resource],
  shared~ : Array[Resource] = [],
) -> Unit {
  let keys = exclusive + shared
  keys.sort()
  for i, key in keys {
    if i == 0 || key != keys[i - 1] {
      self.lock(key, shared=!exclusive.contains(key))
    }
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
