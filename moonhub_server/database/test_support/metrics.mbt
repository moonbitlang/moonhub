///|
// Read statement counters from the maintenance database so the probes never
// contribute to the fixture's counts. No statement text leaves PostgreSQL.
// The locks count includes shared and exclusive queries, even failed try-locks.
async fn transfer_counters(
  admin : @database.Database,
  name : String,
) -> (Int64, Int64, Int64, Int64) {
  let sql =
    // language = SQL
    #|SELECT
    #|  COALESCE(SUM(calls)::bigint, 0) AS calls,
    #|  COALESCE(
    #|    SUM(calls) FILTER (WHERE query ~* '^\s*WITH resource AS .*pg_advisory_xact_lock')::bigint,
    #|    0
    #|  ) AS locks,
    #|  COALESCE(
    #|    SUM(calls) FILTER (
    #|      WHERE query ~* '^\s*SELECT\s+live\.authorized\s+AS\s+archive_chunk_allowed\M'
    #|      OR query ~* '^\s*SELECT\s+art\.\*\s*,\s*live\.id\s+AS\s+live_attempt_id\M'
    #|    )::bigint,
    #|    0
    #|  ) AS checks,
    #|  COALESCE(
    #|    SUM(calls) FILTER (WHERE query ~* '^\s*UPDATE\s+pipeline_provider\s+SET\s+last_seen_ms\s*=')::bigint,
    #|    0
    #|  ) AS renewals
    #|FROM pg_stat_statements
    #|WHERE dbid = (
    #|  SELECT oid
    #|  FROM pg_database
    #|  WHERE datname = $1
    #|)
  let row = admin.query_one(sql, params=[name])
  (
    row.get_name("calls"),
    row.get_name("locks"),
    row.get_name("checks"),
    row.get_name("renewals"),
  )
}

///|
pub struct TransferMetrics {
  chunks : Int64
  checks : Int64
  locks : Int64
  renewals : Int64
}

///|
pub async fn measure_transfer(
  pool : @database.Database,
  archive~ : Bool,
  transfer : async (Ref[Int64]) -> Unit,
) -> TransferMetrics? {
  let current_database_sql =
    // language = SQL
    #|SELECT current_database()::text AS name
  let insert_fixture_times_sql =
    // language = SQL
    #|INSERT INTO fixture_times (scenario, elapsed_ms, chunks, calls, checks, locks)
    #|VALUES ($1, $2, $3, $4, $5, $6)
  let chunks = Ref(0L)
  guard @env.get_env_var("MOONHUB_TEST_POSTGRES_CONTAINER") is Some(_) &&
    @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(path) else {
    transfer(chunks)
    return None
  }
  let name : String = pool.query_one(current_database_sql).get_name("name")
  let mut metrics = None
  @async.with_task_group(group => {
    let db = @database.open_configured_database(
      group,
      postgres_config=path,
      connections=1,
    )
    defer db.close()
    let admin = db

    let (calls0, locks0, checks0, renewals0) = transfer_counters(admin, name)
    let start = @env.now()
    let result = Ok(transfer(chunks)) catch { err => Err(err) }
    let elapsed = (@env.now() - start).reinterpret_as_int64()
    let (calls, locks, checks, renewals) = transfer_counters(admin, name)
    let scenario = if archive { "65 MiB archive" } else { "256 block upload" }
    ignore(
      admin.execute(insert_fixture_times_sql, params=[
        scenario,
        elapsed,
        chunks.val,
        calls - calls0,
        checks - checks0,
        locks - locks0,
      ]),
    )
    if result is Err(err) {
      raise err
    }
    metrics = Some({
      chunks: chunks.val,
      checks: checks - checks0,
      locks: locks - locks0,
      renewals: renewals - renewals0,
    })
  })
  metrics
}
