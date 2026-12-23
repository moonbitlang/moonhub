///|
pub struct WorkerViewRecord {
  id : Int64
  worker_key : String
  state : String
  draining : Bool
  applied_revision : Int64
  last_seen_ms : Int64
  idle_since_ms : Int64
  active : Int64
}

///|
fn decode_worker_view_record(row : @pgclient.Row) -> WorkerViewRecord raise {
  {
    id: row.get_name("id"),
    worker_key: row.get_name("worker_key"),
    state: row.get_name("state"),
    draining: row.get_name("draining"),
    applied_revision: row.get_name("applied_revision"),
    last_seen_ms: row.get_name("last_seen_ms"),
    idle_since_ms: row.get_name("idle_since_ms"),
    active: row.get_name("active"),
  }
}

///|
pub async fn workers(
  tx : @database.DbReadSnapshot,
  provider_id : Int64,
) -> Array[WorkerViewRecord] {
  let sql =
    // language = SQL
    #|SELECT
    #|  w.*,
    #|  (
    #|    SELECT count(*)
    #|    FROM pipeline_job_attempt a
    #|    WHERE a.worker_id = w.id
    #|      AND a.status <> 'completed'
    #|  ) AS active
    #|FROM pipeline_worker w
    #|WHERE w.provider_id = $1
    #|  AND (
    #|    w.state NOT IN ('drained', 'failed')
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_job_attempt a
    #|      WHERE a.worker_id = w.id
    #|        AND a.status <> 'completed'
    #|    )
    #|    OR w.id IN (
    #|      SELECT id
    #|      FROM pipeline_worker
    #|      WHERE provider_id = $2
    #|      ORDER BY id DESC
    #|      LIMIT 100
    #|    )
    #|  )
    #|ORDER BY w.id
  tx
  .query_all(sql, params=[provider_id, provider_id])
  .map(decode_worker_view_record)
}

///|
pub async fn queued_job_count(
  tx : @database.DbReadSnapshot,
  id : Int64,
  version : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS count
    #|FROM (
    $|  \{provider_job_candidates}
    #|    AND EXISTS (
    $|      \{provider_job_route_select}
    #|      LIMIT 1
    #|      OFFSET 0
    #|    )
    #|) AS eligible
  tx.query_one(sql, params=[id, version]).get_name("count")
}

///|
pub async fn registration_provider(
  tx : @database.DbTransaction,
  name : String,
  hash : String,
) -> ProviderRecord? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider
    #|WHERE name = $1
    #|  AND (token_hash = $2 OR registration_hash = $3)
    #|  AND revoked = FALSE FOR UPDATE
  tx.query_opt(sql, params=[name, hash, hash]).map(decode_provider)
}

///|
pub struct ProviderLabel {
  label : String
}

///|
fn decode_provider_label(row : @pgclient.Row) -> ProviderLabel raise {
  { label: row.get_name("label"), }
}

///|
pub async fn provider_labels(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[ProviderLabel] {
  let sql =
    // language = SQL
    #|SELECT label
    #|FROM pipeline_provider_label
    #|WHERE provider_id = $1
  tx.query_all(sql, params=[id]).map(decode_provider_label)
}

///|
pub async fn credential_conflict(
  tx : @database.DbTransaction,
  credential_hash : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_provider
    #|WHERE token_hash = $1
    #|  OR registration_hash = $2
    #|UNION
    #|SELECT id
    #|FROM pipeline_worker
    #|WHERE token_hash = $3
    #|UNION
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE token_hash = $4
  tx
  .query_opt(sql, params=[
    credential_hash, credential_hash, credential_hash, credential_hash,
  ])
  .map(_ => ())
}

///|
pub async fn active_attempt(tx : @database.DbTransaction, id : Int64) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE provider_id = $1
    #|  AND status <> 'completed'
  tx.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn register_controller(
  tx : @database.DbTransaction,
  mode : String,
  hash : String,
  credential_hash : String,
  schema : Array[@protocol.ConfigField],
  config : Map[String, String],
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET
    #|  mode = $1,
    #|  registration_hash = $2,
    #|  token_hash = $3,
    #|  config_schema = $4,
    #|  config_json = $5,
    #|  config_revision = 1,
    #|  control_status = 'pending'
    #|WHERE id = $6
  tx.execute(sql, params=[
    mode,
    hash,
    credential_hash,
    ToJson::to_json(schema).stringify(),
    ToJson::to_json(config).stringify(),
    id,
  ])
}

///|
let select_pipeline_provider_sql : String =
  // language = SQL
  #|SELECT *
  #|FROM pipeline_provider
  #|WHERE id = $1
  #|  AND revoked = FALSE

///|
pub async fn control_provider(
  tx : @database.DbReadSnapshot,
  id : Int64,
) -> ProviderRecord? {
  tx.query_opt(select_pipeline_provider_sql, params=[id]).map(decode_provider)
}

///|
pub async fn update_configuration(
  tx : @database.DbTransaction,
  config : Map[String, String],
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET config_json = $1,
    #|  config_revision = config_revision + 1,
    #|  control_status = 'pending'
    #|WHERE id = $2
  tx.execute(sql, params=[ToJson::to_json(config).stringify(), id])
}

///|
pub async fn publish_configuration(
  tx : @database.DbTransaction,
  schema : Array[@protocol.ConfigField],
  config : Map[String, String],
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET
    #|  config_schema = $1,
    #|  config_json = $2,
    #|  config_revision = config_revision + 1,
    #|  control_status = 'pending'
    #|WHERE id = $3
  tx.execute(sql, params=[
    ToJson::to_json(schema).stringify(),
    ToJson::to_json(config).stringify(),
    id,
  ])
}

///|
pub async fn config_revision(tx : @database.DbTransaction, id : Int64) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT config_revision
    #|FROM pipeline_provider
    #|WHERE id = $1
  tx.query_one(sql, params=[id]).get_name("config_revision")
}

///|
pub async fn drain_stale_workers(
  tx : @database.DbTransaction,
  id : Int64,
  cutoff : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_worker
    #|SET draining = TRUE,
    #|  state = 'failed'
    #|WHERE provider_id = $1
    #|  AND last_seen_ms < $2
    #|  AND state NOT IN ('drained', 'failed')
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_job_attempt a
    #|    WHERE a.worker_id = pipeline_worker.id
    #|      AND a.status <> 'completed'
    #|  )
  tx.execute(sql, params=[id, cutoff])
}

///|
pub async fn sync_controller(
  tx : @database.DbTransaction,
  controller_id : String,
  until_ms : Int64,
  now : Int64,
  observed : Int64,
  applied : Int64,
  status : String,
  protocol : Int64,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET
    #|  controller_id = $1,
    #|  controller_until_ms = $2,
    #|  last_seen_ms = $3,
    #|  observed_revision = $4,
    #|  applied_revision = $5,
    #|  control_status = $6,
    #|  environment_protocol = $7
    #|WHERE id = $8
  tx.execute(sql, params=[
    controller_id, until_ms, now, observed, applied, status, protocol, id,
  ])
}

///|
pub struct WorkerKey {
  token_hash : String
}

///|
fn decode_worker_key(row : @pgclient.Row) -> WorkerKey raise {
  { token_hash: row.get_name("token_hash"), }
}

///|
pub async fn worker_key(
  tx : @database.DbTransaction,
  id : Int64,
  key : String,
) -> WorkerKey? {
  let sql =
    // language = SQL
    #|SELECT token_hash
    #|FROM pipeline_worker
    #|WHERE provider_id = $1
    #|  AND worker_key = $2
  tx.query_opt(sql, params=[id, key]).map(decode_worker_key)
}

///|
pub async fn register_worker(
  tx : @database.DbTransaction,
  id : Int64,
  key : String,
  hash : String,
  now : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_worker (provider_id, worker_key, token_hash, last_seen_ms, idle_since_ms)
    #|VALUES ($1, $2, $3, $4, $5)
  tx.execute(sql, params=[id, key, hash, now, now])
}

///|
pub async fn worker_view(
  tx : @database.DbTransaction,
  id : Int64,
  key : String,
) -> WorkerViewRecord {
  let sql =
    // language = SQL
    #|SELECT
    #|  w.*,
    #|  (
    #|    SELECT count(*)
    #|    FROM pipeline_job_attempt a
    #|    WHERE a.worker_id = w.id
    #|      AND a.status <> 'completed'
    #|  ) AS active
    #|FROM pipeline_worker w
    #|WHERE w.provider_id = $1
    #|  AND w.worker_key = $2
  decode_worker_view_record(tx.query_one(sql, params=[id, key]))
}

///|
pub async fn worker_by_token(
  tx : @database.DbTransaction,
  hash : String,
) -> WorkerRecord? {
  let sql =
    // language = SQL
    #|SELECT
    #|  w.*,
    #|  p.paused,
    #|  p.revoked,
    #|  p.config_revision,
    #|  p.config_json,
    #|  p.mode AS provider_mode,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_provider_label l
    #|    WHERE l.provider_id = p.id
    #|      AND l.label = 'windows'
    #|  ) AS windows_provider
    #|FROM pipeline_worker w
    #|JOIN pipeline_provider p ON p.id = w.provider_id
    #|WHERE w.token_hash = $1
    #|  AND p.revoked = FALSE FOR UPDATE OF w
  tx.query_opt(sql, params=[hash]).map(decode_worker)
}

///|
pub async fn has_environment(
  tx : @database.DbTransaction,
  environment_id : Int64,
  provider_id : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM pipeline_provider_environment
    #|WHERE id = $1
    #|  AND provider_id = $2
    #|  AND current_environment_id IS NOT NULL
  tx.query_opt(sql, params=[environment_id, provider_id]).map(_ => ())
}

///|
pub async fn worker_busy(tx : @database.DbTransaction, id : Int64) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE worker_id = $1
    #|  AND status <> 'completed'
  tx.query_opt(sql, params=[id]).map(_ => ())
}

///|
pub async fn sync_worker(
  tx : @database.DbTransaction,
  state : String,
  now : Int64,
  applied : Int64,
  idle : Int64,
  protocol : Int64,
  prepared : Array[String],
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_worker
    #|SET
    #|  state = $1,
    #|  last_seen_ms = $2,
    #|  applied_revision = $3,
    #|  idle_since_ms = $4,
    #|  environment_protocol = $5,
    #|  prepared_environments_json = $6
    #|WHERE id = $7
  tx.execute(sql, params=[
    state,
    now,
    applied,
    idle,
    protocol,
    ToJson::to_json(prepared).stringify(),
    id,
  ])
}

///|
pub async fn drain_worker(
  tx : @database.DbTransaction,
  worker_id : Int64,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_worker
    #|SET draining = TRUE
    #|WHERE id = $1
    #|  AND provider_id = $2
  tx.execute(sql, params=[worker_id, id])
}

///|
pub async fn isolate_worker(
  tx : @database.DbTransaction,
  revision : Int64,
  worker_id : Int64,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_worker
    #|SET isolation_revision = $1
    #|WHERE id = $2
    #|  AND provider_id = $3
    #|  AND draining = FALSE
    #|  AND state NOT IN ('failed', 'drained')
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_job_attempt
    #|    WHERE worker_id = pipeline_worker.id
    #|  )
  tx.execute(sql, params=[revision, worker_id, id])
}

///|
pub struct HistoricalEnvironment {
  id : Int64
  environment : @environment.Definition
}

///|
fn decode_historical_environment(
  row : @pgclient.Row,
) -> HistoricalEnvironment raise {
  {
    id: row.get_name("id"),
    environment: @json.from_json(
      @json.parse((row.get_name("environment_json") : String)),
    ),
  }
}

///|
pub async fn queued_environment(
  tx : @database.DbTransaction,
  provider_id : Int64,
  version : Int64,
  cursor : Int64,
) -> HistoricalEnvironment? {
  let sql =
    // language = SQL
    #|SELECT e.id, e.environment_json
    #|FROM (
    $|  \{provider_job_candidates}
    #|) queued
    #|JOIN pipeline_provider_environment e ON e.provider_id = $1
    #|  AND e.current_environment_id IS NOT NULL
    #|WHERE EXISTS (
    #|  SELECT 1
    #|  FROM pipeline_provider_job_routing route
    #|  WHERE route.provider_id = e.provider_id
    #|    AND route.job_id = queued.id
    #|    AND route.environment_id = e.id
    #|  LIMIT 1
    #|  OFFSET 0
    #|)
    #|ORDER BY CASE
    #|  WHEN CAST($3 AS BIGINT) < 0 THEN queued.id
    #|  ELSE CASE
    #|  WHEN e.id > $3 THEN 0
    #|  ELSE 1
    #|END END, e.id
    #|LIMIT 1
  tx
  .query_opt(sql, params=[provider_id, version, cursor])
  .map(decode_historical_environment)
}
