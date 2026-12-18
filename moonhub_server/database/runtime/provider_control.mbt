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
fn decode_worker_view_record(row : @database.DbRow) -> WorkerViewRecord raise {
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
  tx
  .query_all(
    "SELECT w.*, (SELECT count(*) FROM pipeline_job_attempt a WHERE a.worker_id=w.id AND a.status<>'completed') AS active FROM pipeline_worker w WHERE w.provider_id=? AND (w.state NOT IN ('drained','failed') OR EXISTS (SELECT 1 FROM pipeline_job_attempt a WHERE a.worker_id=w.id AND a.status<>'completed') OR w.id IN (SELECT id FROM pipeline_worker WHERE provider_id=? ORDER BY id DESC LIMIT 100)) ORDER BY w.id",
    params=[provider_id, provider_id],
  )
  .map(decode_worker_view_record)
}

///|
pub async fn queued_job_count(
  tx : @database.DbReadSnapshot,
  id : Int64,
  version : Int64,
) -> Int64 {
  tx
  .query_one(
    (
      $|SELECT count(*) AS count FROM (
      $|  \{provider_job_candidates}
      $|  AND EXISTS (\{provider_job_route_select} LIMIT 1 OFFSET 0)
      $|) AS eligible
    ),
    params=[id, version],
  )
  .get_name("count")
}

///|
pub async fn registration_provider(
  tx : @database.DbTransaction,
  name : String,
  hash : String,
) -> ProviderRecord? {
  tx
  .query_opt(
    "SELECT * FROM pipeline_provider WHERE name=? AND (token_hash=? OR registration_hash=?) AND revoked=0",
    params=[name, hash, hash],
  )
  .map(decode_provider)
}

///|
pub struct ProviderLabel {
  label : String
}

///|
fn decode_provider_label(row : @database.DbRow) -> ProviderLabel raise {
  { label: row.get_name("label"), }
}

///|
pub async fn provider_labels(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[ProviderLabel] {
  tx
  .query_all("SELECT label FROM pipeline_provider_label WHERE provider_id=?", params=[
    id,
  ])
  .map(decode_provider_label)
}

///|
pub async fn credential_conflict(
  tx : @database.DbTransaction,
  credential_hash : String,
) -> Unit? {
  tx
  .query_opt(
    "SELECT id FROM pipeline_provider WHERE token_hash=? OR registration_hash=? UNION SELECT id FROM pipeline_worker WHERE token_hash=? UNION SELECT id FROM pipeline_job_attempt WHERE token_hash=?",
    params=[credential_hash, credential_hash, credential_hash, credential_hash],
  )
  .map(_ => ())
}

///|
pub async fn active_attempt(tx : @database.DbTransaction, id : Int64) -> Unit? {
  tx
  .query_opt(
    "SELECT id FROM pipeline_job_attempt WHERE provider_id=? AND status<>'completed'",
    params=[id],
  )
  .map(_ => ())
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
  tx.execute(
    "UPDATE pipeline_provider SET mode=?,registration_hash=?,token_hash=?,config_schema=?,config_json=?,config_revision=1,control_status='pending' WHERE id=?",
    params=[
      mode,
      hash,
      credential_hash,
      ToJson::to_json(schema).stringify(),
      ToJson::to_json(config).stringify(),
      id,
    ],
  )
}

///|
pub async fn control_provider(
  tx : @database.DbReadSnapshot,
  id : Int64,
) -> ProviderRecord? {
  tx
  .query_opt("SELECT * FROM pipeline_provider WHERE id=? AND revoked=0", params=[
    id,
  ])
  .map(decode_provider)
}

///|
pub async fn update_configuration(
  tx : @database.DbTransaction,
  config : Map[String, String],
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_provider SET config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?",
    params=[ToJson::to_json(config).stringify(), id],
  )
}

///|
pub async fn publish_configuration(
  tx : @database.DbTransaction,
  schema : Array[@protocol.ConfigField],
  config : Map[String, String],
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_provider SET config_schema=?,config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?",
    params=[
      ToJson::to_json(schema).stringify(),
      ToJson::to_json(config).stringify(),
      id,
    ],
  )
}

///|
pub async fn config_revision(tx : @database.DbTransaction, id : Int64) -> Int64 {
  tx
  .query_one("SELECT config_revision FROM pipeline_provider WHERE id=?", params=[
    id,
  ])
  .get_name("config_revision")
}

///|
pub async fn drain_stale_workers(
  tx : @database.DbTransaction,
  id : Int64,
  cutoff : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_worker SET draining=1,state='failed' WHERE provider_id=? AND last_seen_ms<? AND state NOT IN ('drained','failed') AND NOT EXISTS (SELECT 1 FROM pipeline_job_attempt a WHERE a.worker_id=pipeline_worker.id AND a.status<>'completed')",
    params=[id, cutoff],
  )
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
  tx.execute(
    "UPDATE pipeline_provider SET controller_id=?,controller_until_ms=?,last_seen_ms=?,observed_revision=?,applied_revision=?,control_status=?,environment_protocol=? WHERE id=?",
    params=[
      controller_id, until_ms, now, observed, applied, status, protocol, id,
    ],
  )
}

///|
pub struct WorkerKey {
  token_hash : String
}

///|
fn decode_worker_key(row : @database.DbRow) -> WorkerKey raise {
  { token_hash: row.get_name("token_hash"), }
}

///|
pub async fn worker_key(
  tx : @database.DbTransaction,
  id : Int64,
  key : String,
) -> WorkerKey? {
  tx
  .query_opt(
    "SELECT token_hash FROM pipeline_worker WHERE provider_id=? AND worker_key=?",
    params=[id, key],
  )
  .map(decode_worker_key)
}

///|
pub async fn register_worker(
  tx : @database.DbTransaction,
  id : Int64,
  key : String,
  hash : String,
  now : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_worker(provider_id,worker_key,token_hash,last_seen_ms,idle_since_ms) VALUES(?,?,?,?,?)",
    params=[id, key, hash, now, now],
  )
}

///|
pub async fn worker_view(
  tx : @database.DbTransaction,
  id : Int64,
  key : String,
) -> WorkerViewRecord {
  decode_worker_view_record(
    tx.query_one(
      "SELECT w.*, (SELECT count(*) FROM pipeline_job_attempt a WHERE a.worker_id=w.id AND a.status<>'completed') AS active FROM pipeline_worker w WHERE w.provider_id=? AND w.worker_key=?",
      params=[id, key],
    ),
  )
}

///|
pub async fn worker_by_token(
  tx : @database.DbTransaction,
  hash : String,
) -> WorkerRecord? {
  tx
  .query_opt(
    "SELECT w.*, p.paused,p.revoked,p.config_revision,p.config_json,p.mode AS provider_mode, EXISTS (SELECT 1 FROM pipeline_provider_label l WHERE l.provider_id=p.id AND l.label='windows') AS windows_provider FROM pipeline_worker w JOIN pipeline_provider p ON p.id=w.provider_id WHERE w.token_hash=? AND p.revoked=0",
    params=[hash],
  )
  .map(decode_worker)
}

///|
pub async fn has_environment(
  tx : @database.DbTransaction,
  environment_id : Int64,
  provider_id : Int64,
) -> Unit? {
  tx
  .query_opt(
    "SELECT 1 FROM pipeline_provider_environment WHERE id=? AND provider_id=? AND current_environment_id IS NOT NULL",
    params=[environment_id, provider_id],
  )
  .map(_ => ())
}

///|
pub async fn worker_busy(tx : @database.DbTransaction, id : Int64) -> Unit? {
  tx
  .query_opt(
    "SELECT id FROM pipeline_job_attempt WHERE worker_id=? AND status<>'completed'",
    params=[id],
  )
  .map(_ => ())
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
  tx.execute(
    "UPDATE pipeline_worker SET state=?,last_seen_ms=?,applied_revision=?,idle_since_ms=?,environment_protocol=?,prepared_environments_json=? WHERE id=?",
    params=[
      state,
      now,
      applied,
      idle,
      protocol,
      ToJson::to_json(prepared).stringify(),
      id,
    ],
  )
}

///|
pub async fn drain_worker(
  tx : @database.DbTransaction,
  worker_id : Int64,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_worker SET draining=1 WHERE id=? AND provider_id=?",
    params=[worker_id, id],
  )
}

///|
pub async fn isolate_worker(
  tx : @database.DbTransaction,
  revision : Int64,
  worker_id : Int64,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE pipeline_worker SET isolation_revision=? WHERE id=? AND provider_id=? AND draining=0 AND state NOT IN ('failed','drained') AND NOT EXISTS (SELECT 1 FROM pipeline_job_attempt WHERE worker_id=pipeline_worker.id)",
    params=[revision, worker_id, id],
  )
}

///|
pub struct HistoricalEnvironment {
  id : Int64
  environment : @environment.Definition
}

///|
fn decode_historical_environment(
  row : @database.DbRow,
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
  tx
  .query_opt(
    (
      $|SELECT e.id, e.environment_json
      $|FROM (\{provider_job_candidates}) queued
      $|JOIN pipeline_provider_environment e ON e.provider_id=? AND e.current_environment_id IS NOT NULL
      $|WHERE EXISTS (
      $|  SELECT 1 FROM pipeline_provider_job_routing route
      $|  WHERE route.provider_id=e.provider_id AND route.job_id=queued.id AND route.environment_id=e.id
      $|  LIMIT 1 OFFSET 0
      $|)
      $|ORDER BY CASE WHEN CAST(? AS BIGINT)<0 THEN queued.id ELSE CASE WHEN e.id>? THEN 0 ELSE 1 END END, e.id
      $|LIMIT 1
    ),
    params=[provider_id, version, provider_id, cursor, cursor],
  )
  .map(decode_historical_environment)
}
