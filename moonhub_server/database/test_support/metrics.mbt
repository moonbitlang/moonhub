///|
// Read statement counters from the maintenance database so the probes never
// contribute to the fixture's counts. No statement text leaves PostgreSQL.
async fn transfer_counters(
  admin : @database.DbClient,
  name : String,
) -> (Int64, Int64, Int64, Int64) {
  let row = admin.query_one(
    (
      #|SELECT COALESCE(sum(calls),0) AS calls,
      #| COALESCE(sum(calls) FILTER (WHERE ltrim(query) LIKE 'SELECT pg_advisory_xact_lock(%'),0) AS locks,
      #| COALESCE(sum(calls) FILTER (WHERE ltrim(query) LIKE 'SELECT live.authorized AS archive_chunk_allowed%'
      #|   OR ltrim(query) LIKE 'SELECT art.*, live.id AS live_attempt_id%'),0) AS checks,
      #| COALESCE(sum(calls) FILTER (WHERE ltrim(query) LIKE 'UPDATE pipeline_provider SET last_seen_ms%'),0) AS renewals
      #|FROM pg_stat_statements WHERE dbid=(SELECT oid FROM pg_database WHERE datname=?)
    ),
    params=[name],
  )
  (
    row.get_name("calls"),
    row.get_name("locks"),
    row.get_name("checks"),
    row.get_name("renewals"),
  )
}

///|
pub async fn measure_transfer(
  pool : @database.Database,
  archive~ : Bool,
  transfer : async (Ref[Int64]) -> Unit,
) -> Unit {
  let chunks = Ref(0L)
  guard @env.get_env_var("MOONHUB_TEST_POSTGRES_CONTAINER") is Some(_) &&
    @env.get_env_var("MOONHUB_TEST_POSTGRES_CONFIG") is Some(path) else {
    return transfer(chunks)
  }
  let name : String = pool.with_client(client => {
    client.query_one("SELECT current_database()::text AS name").get_name("name")
  })
  @async.with_task_group(group => {
    let db = @database.open_configured_database(
      group,
      postgres_config=path,
      connections=1,
    )
    defer db.close()
    db.with_client(admin => {
      let (calls0, locks0, checks0, renewals0) = transfer_counters(admin, name)
      let start = @env.now()
      let result = Ok(transfer(chunks)) catch { err => Err(err) }
      let elapsed = (@env.now() - start).reinterpret_as_int64()
      let (calls, locks, checks, renewals) = transfer_counters(admin, name)
      let scenario = if archive { "65 MiB archive" } else { "256 block upload" }
      ignore(
        admin.execute(
          "INSERT INTO fixture_times(scenario,elapsed_ms,chunks,calls,checks,locks) VALUES(?,?,?,?,?,?)",
          params=[
            scenario,
            elapsed,
            chunks.val,
            calls - calls0,
            checks - checks0,
            locks - locks0,
          ],
        ),
      )
      if result is Err(err) {
        raise err
      }
      if archive {
        // Initial snapshot, pre-generation check, then exactly one per chunk.
        assert_eq(checks - checks0, chunks.val + 2L)
        assert_eq(locks - locks0, 0L)
      } else {
        // Include the final block-list PUT. A heartbeat can be in flight at
        // either sample boundary, between acquiring the lock and renewing.
        assert_eq(chunks.val, 256L)
        assert_eq(checks - checks0, 4L * (chunks.val + 1L))
        assert_true(
          locks - locks0 <= 2L * (chunks.val + 1L) + renewals - renewals0 + 1L,
        )
      }
    })
  })
}
