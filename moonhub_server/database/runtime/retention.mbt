///|
pub struct RetentionPolicyRow {
  log_retention_days : Int64?
  archive_retention_days : Int64?
  ref_retention_days : Int64?
  updated_at : String
}

///|
pub async fn load_retention_policy(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> RetentionPolicyRow? {
  let sql =
    // language = SQL
    #|SELECT log_retention_days, archive_retention_days, ref_retention_days, updated_at
    #|FROM repository_retention_policy
    #|WHERE repository_id = $1
  client
  .query_opt(sql, params=[repository_id.0])
  .map(row => {
    log_retention_days: row.get_name("log_retention_days"),
    archive_retention_days: row.get_name("archive_retention_days"),
    ref_retention_days: row.get_name("ref_retention_days"),
    updated_at: row.get_name("updated_at"),
  })
}

///|
pub async fn save_retention_policy(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  log_retention_days : Int64?,
  archive_retention_days : Int64?,
  ref_retention_days : Int64?,
  updated_by : @domain.UserId,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_retention_policy (
    #|  repository_id, log_retention_days, archive_retention_days, ref_retention_days, updated_by
    #|)
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT (repository_id) DO UPDATE
    #|SET log_retention_days = excluded.log_retention_days,
    #|    archive_retention_days = excluded.archive_retention_days,
    #|    ref_retention_days = excluded.ref_retention_days,
    #|    updated_by = excluded.updated_by,
    #|    updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  ignore(
    tx.execute(sql, params=[
      repository_id.0,
      log_retention_days,
      archive_retention_days,
      ref_retention_days,
      updated_by.0,
    ]),
  )
}

///|
pub struct RetentionRunRow {
  id : Int64
  number : Int64
  status : String
  source_ref : String
  updated_at : String
  finished_at_ms : Int64?
  protected_merge_check : Bool
  protected_reuse : Bool
  log_bytes : Int64
  unexpired_log_attempts : Int64
}

///|
pub async fn list_retention_runs(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RetentionRunRow] {
  let sql =
    // language = SQL
    #|SELECT
    #|  r.id,
    #|  r.number,
    #|  r.status,
    #|  r.source_ref,
    #|  r.updated_at,
    #|  r.finished_at_ms,
    #|  (
    #|    r.merge_check_id IS NOT NULL
    #|    AND EXISTS (
    #|      SELECT 1
    #|      FROM merge_check mc
    #|      JOIN merge_request mr ON mr.id = mc.merge_request_id
    #|      WHERE mc.id = r.merge_check_id
    #|        AND mr.status = 'open'
    #|    )
    #|  ) AS protected_merge_check,
    #|  (
    #|    EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_run child
    #|      WHERE child.public_run_id = r.id
    #|        AND child.status <> 'completed'
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_job j
    #|      JOIN pipeline_job_reuse u ON u.source_job_id = j.id
    #|      JOIN pipeline_job consumer ON consumer.id = u.job_id
    #|      JOIN pipeline_run cr ON cr.id = consumer.run_id
    #|      WHERE j.run_id = r.id
    #|        AND cr.status <> 'completed'
    #|    )
    #|  ) AS protected_reuse,
    #|  COALESCE((
    #|    SELECT SUM(a.log_bytes)::bigint
    #|    FROM pipeline_job j
    #|    JOIN pipeline_job_attempt a ON a.job_id = j.id
    #|    WHERE j.run_id = r.id
    #|      AND a.logs_expired_at IS NULL
    #|  ), 0)::bigint AS log_bytes,
    #|  COALESCE((
    #|    SELECT COUNT(*)::bigint
    #|    FROM pipeline_job j
    #|    JOIN pipeline_job_attempt a ON a.job_id = j.id
    #|    WHERE j.run_id = r.id
    #|      AND a.status = 'completed'
    #|      AND a.logs_expired_at IS NULL
    #|      AND (a.log_bytes > 0
    #|        OR EXISTS (SELECT 1 FROM pipeline_log_chunk c WHERE c.attempt_id = a.id)
    #|        OR EXISTS (SELECT 1 FROM pipeline_log_tail t WHERE t.attempt_id = a.id))
    #|  ), 0)::bigint AS unexpired_log_attempts
    #|FROM pipeline_run r
    #|WHERE r.repository_id = $1
    #|ORDER BY r.id ASC
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => {
    id: row.get_name("id"),
    number: row.get_name("number"),
    status: row.get_name("status"),
    source_ref: row.get_name("source_ref"),
    updated_at: row.get_name("updated_at"),
    finished_at_ms: row.get_name("finished_at_ms"),
    protected_merge_check: row.get_name("protected_merge_check"),
    protected_reuse: row.get_name("protected_reuse"),
    log_bytes: row.get_name("log_bytes"),
    unexpired_log_attempts: row.get_name("unexpired_log_attempts"),
  })
}

///|
pub struct RetentionRefEventRow {
  id : Int64
  state : String
  pin_ref : String
  created_at : String
}

///|
pub async fn list_retention_ref_events(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[RetentionRefEventRow] {
  let sql =
    // language = SQL
    #|SELECT id, state, pin_ref, created_at
    #|FROM repository_ref_event
    #|WHERE repository_id = $1
    #|ORDER BY id ASC
  client
  .query_all(sql, params=[repository_id.0])
  .map(row => {
    id: row.get_name("id"),
    state: row.get_name("state"),
    pin_ref: row.get_name("pin_ref"),
    created_at: row.get_name("created_at"),
  })
}

///|
pub async fn expire_completed_run_logs_tx(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  cutoff_utc : String,
) -> (Int64, Int64) {
  let select_sql =
    // language = SQL
    #|SELECT a.id, a.log_bytes
    #|FROM pipeline_job_attempt a
    #|JOIN pipeline_job j ON j.id = a.job_id
    #|JOIN pipeline_run r ON r.id = j.run_id
    #|WHERE r.repository_id = $1
    #|  AND r.status = 'completed'
    #|  AND a.status = 'completed'
    #|  AND a.logs_expired_at IS NULL
    #|  AND r.updated_at <= $2
    #|  AND (a.log_bytes > 0
    #|    OR EXISTS (SELECT 1 FROM pipeline_log_chunk c WHERE c.attempt_id = a.id)
    #|    OR EXISTS (SELECT 1 FROM pipeline_log_tail t WHERE t.attempt_id = a.id))
    #|FOR UPDATE OF a
  let rows = tx.query_all(select_sql, params=[repository_id.0, cutoff_utc])
  if rows.is_empty() {
    return (0L, 0L)
  }
  let ids : Array[Int64] = []
  let mut bytes = 0L
  for row in rows {
    ids.push(row.get_name("id"))
    bytes += (row.get_name("log_bytes") : Int64)
  }
  let del_chunks =
    // language = SQL
    #|DELETE FROM pipeline_log_chunk WHERE attempt_id = ANY($1::bigint[])
  let del_tails =
    // language = SQL
    #|DELETE FROM pipeline_log_tail WHERE attempt_id = ANY($1::bigint[])
  let mark_expired =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET logs_expired_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    #|    log_bytes = 0
    #|WHERE id = ANY($1::bigint[])
  ignore(tx.execute(del_chunks, params=[ids]))
  ignore(tx.execute(del_tails, params=[ids]))
  ignore(tx.execute(mark_expired, params=[ids]))
  (ids.length().to_int64(), bytes)
}

///|
pub async fn enqueue_ref_garbage_tx(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  ref_name : String,
  expected_oid : String,
  kind : String,
  run_id : Int64?,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO repository_ref_garbage (repository_id, ref_name, expected_oid, kind, run_id)
    #|VALUES ($1, $2, $3, $4, $5)
    #|ON CONFLICT (repository_id, ref_name) DO UPDATE
    #|SET expected_oid = excluded.expected_oid,
    #|    kind = excluded.kind,
    #|    run_id = excluded.run_id,
    #|    next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
  ignore(
    tx.execute(sql, params=[
      repository_id.0,
      ref_name,
      expected_oid,
      kind,
      run_id,
    ]),
  )
}

///|
pub struct RefGarbageRow {
  id : Int64
  repository_id : @domain.RepositoryId
  owner : String
  name : String
  ref_name : String
  expected_oid : String
  kind : String
  run_id : Int64?
  attempts : Int64
}

///|
pub async fn list_due_ref_garbage(
  client : @database.Database,
  repository_id : @domain.RepositoryId?,
  limit~ : Int64 = 100L,
) -> Array[RefGarbageRow] {
  let sql =
    // language = SQL
    #|SELECT
    #|  g.id,
    #|  g.repository_id,
    #|  n.name_key AS owner,
    #|  r.name,
    #|  g.ref_name,
    #|  g.expected_oid,
    #|  g.kind,
    #|  g.run_id,
    #|  g.attempts
    #|FROM repository_ref_garbage g
    #|JOIN repository r ON r.id = g.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|WHERE ($1::bigint IS NULL OR g.repository_id = $1)
    #|  AND g.next_attempt_at <= to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|ORDER BY g.next_attempt_at ASC, g.id ASC
    #|LIMIT $2
  let repo_param : Int64? = repository_id.map(id => id.0)
  client
  .query_all(sql, params=[repo_param, limit])
  .map(row => {
    id: row.get_name("id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    ref_name: row.get_name("ref_name"),
    expected_oid: row.get_name("expected_oid"),
    kind: row.get_name("kind"),
    run_id: row.get_name("run_id"),
    attempts: row.get_name("attempts"),
  })
}

///|
pub async fn count_ref_garbage(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM repository_ref_garbage
    #|WHERE repository_id = $1
  client.query_one(sql, params=[repository_id.0]).get_name("count")
}

///|
pub async fn delete_ref_garbage(
  client : @database.Database,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_ref_garbage WHERE id = $1
  client.execute(sql, params=[id])
}

///|
pub async fn retry_ref_garbage(
  client : @database.Database,
  id : Int64,
  error : String,
  delay_seconds~ : Int64 = 15L,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository_ref_garbage
    #|SET attempts = attempts + 1,
    #|    last_error = $2,
    #|    next_attempt_at = to_char(clock_timestamp() AT TIME ZONE 'UTC' + ($3::bigint * interval '1 second'), 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  client.execute(sql, params=[id, error, delay_seconds])
}

///|
pub async fn ref_garbage_protected(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  kind : String,
  ref_name : String,
  run_id : Int64?,
) -> Bool {
  if kind == "push_event" || kind == "push_base" {
    let event_sql =
      // language = SQL
      #|SELECT 1
      #|FROM repository_ref_event
      #|WHERE repository_id = $1
      #|  AND state IN ('prepared', 'committed', 'ready')
      #|  AND (pin_ref = $2 OR ('refs/moonhub/push-bases/' || id::text) = $2)
      #|LIMIT 1
    return client.query_opt(event_sql, params=[repository_id.0, ref_name])
      is Some(_)
  }
  let pin_ref = match ref_name.strip_prefix("refs/moonhub/source-archives/") {
    Some(suffix) => "refs/moonhub/pipelines/" + suffix.to_owned()
    None =>
      match ref_name.strip_prefix("refs/moonhub/archive-metadata/") {
        Some(suffix) => "refs/moonhub/pipelines/" + suffix.to_owned()
        None => ref_name
      }
  }
  let run_sql =
    // language = SQL
    #|SELECT 1
    #|FROM pipeline_run r
    #|WHERE r.repository_id = $1
    #|  AND (r.source_ref = $2 OR ($3::bigint IS NOT NULL AND r.id = $3))
    #|  AND (
    #|    r.status <> 'completed'
    #|    OR (
    #|      r.merge_check_id IS NOT NULL
    #|      AND EXISTS (
    #|        SELECT 1 FROM merge_check mc
    #|        JOIN merge_request mr ON mr.id = mc.merge_request_id
    #|        WHERE mc.id = r.merge_check_id AND mr.status = 'open'
    #|      )
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1 FROM pipeline_run child
    #|      WHERE child.public_run_id = r.id AND child.status <> 'completed'
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1 FROM pipeline_job j
    #|      JOIN pipeline_job_reuse u ON u.source_job_id = j.id
    #|      JOIN pipeline_job consumer ON consumer.id = u.job_id
    #|      JOIN pipeline_run cr ON cr.id = consumer.run_id
    #|      WHERE j.run_id = r.id AND cr.status <> 'completed'
    #|    )
    #|  )
    #|LIMIT 1
  client.query_opt(run_sql, params=[repository_id.0, pin_ref, run_id])
  is Some(_)
}

///|
pub async fn utc_cutoff_before_days(
  client : @database.Database,
  days : Int64,
  now_utc? : String,
) -> String {
  match now_utc {
    Some(base) => {
      let sql =
        // language = SQL
        #|SELECT to_char(to_timestamp($1, 'YYYY-MM-DD HH24:MI:SS') - ($2::bigint * interval '1 day'), 'YYYY-MM-DD HH24:MI:SS') AS cutoff
      client.query_one(sql, params=[base, days]).get_name("cutoff")
    }
    None => {
      let sql =
        // language = SQL
        #|SELECT to_char((clock_timestamp() AT TIME ZONE 'UTC') - ($1::bigint * interval '1 day'), 'YYYY-MM-DD HH24:MI:SS') AS cutoff
      client.query_one(sql, params=[days]).get_name("cutoff")
    }
  }
}
