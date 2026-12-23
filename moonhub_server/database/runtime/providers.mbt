///|
// Authentication also reads these records. Only parse settings when the
// caller actually needs them, preserving errors for older stored profiles.
struct ProviderSettings {
  encoded : String
}

///|
pub fn ProviderSettings::values(
  self : ProviderSettings,
) -> Map[String, String] raise {
  @json.from_json(@json.parse(self.encoded))
}

///|
pub fn ProviderSettings::execution_mode(
  self : ProviderSettings,
) -> String? raise {
  match @json.parse(self.encoded) {
    { "execution_mode": String(mode), .. } => Some(mode)
    _ => None
  }
}

///|
pub fn ProviderSettings::max_workers(self : ProviderSettings) -> String? raise {
  match @json.parse(self.encoded) {
    { "max_workers": String(value), .. } => Some(value)
    _ => None
  }
}

///|
pub fn ProviderRecord::schema(
  self : ProviderRecord,
) -> Array[@protocol.ConfigField] raise {
  @json.from_json(@json.parse(self.config_schema))
}

///|
// Repeated registrations compare the original serialized schema byte for byte.
pub fn ProviderRecord::matches_schema(
  self : ProviderRecord,
  schema : Array[@protocol.ConfigField],
) -> Bool {
  self.config_schema == ToJson::to_json(schema).stringify()
}

///|
pub fn WorkerRecord::prepared_environments(
  self : WorkerRecord,
) -> Array[String] raise {
  @json.from_json(@json.parse(self.prepared_environments_json))
}

///|
pub struct ProviderRecord {
  id : Int64
  name : String
  last_seen_ms : Int64?
  mode : String
  paused : Bool
  revoked : Bool
  repository_scope : String
  config_revision : Int64
  settings : ProviderSettings
  priv config_schema : String
  token_hash : String
  environment_protocol : Int64
  observed_revision : Int64
  applied_revision : Int64
  control_status : String
  controller_id : String?
  controller_until_ms : Int64
}

///|
fn decode_provider(row : @pgclient.Row) -> ProviderRecord raise {
  {
    id: row.get_name("id"),
    name: row.get_name("name"),
    last_seen_ms: row.get_name("last_seen_ms"),
    mode: row.get_name("mode"),
    paused: row.get_name("paused"),
    revoked: row.get_name("revoked"),
    repository_scope: row.get_name("repository_scope"),
    config_revision: row.get_name("config_revision"),
    settings: { encoded: row.get_name("config_json"), },
    config_schema: row.get_name("config_schema"),
    token_hash: row.get_name("token_hash"),
    environment_protocol: row.get_name("environment_protocol"),
    observed_revision: row.get_name("observed_revision"),
    applied_revision: row.get_name("applied_revision"),
    control_status: row.get_name("control_status"),
    controller_id: row.get_name("controller_id"),
    controller_until_ms: row.get_name("controller_until_ms"),
  }
}

///|
pub struct WorkerRecord {
  id : Int64
  provider_id : Int64
  config_revision : Int64
  state : String
  draining : Bool
  provider_mode : String
  windows_provider : Bool
  idle_since_ms : Int64
  paused : Bool
  isolation_revision : Int64
  settings : ProviderSettings
  environment_protocol : Int64
  priv prepared_environments_json : String
  applied_revision : Int64
}

///|
fn decode_worker(row : @pgclient.Row) -> WorkerRecord raise {
  {
    id: row.get_name("id"),
    provider_id: row.get_name("provider_id"),
    config_revision: row.get_name("config_revision"),
    state: row.get_name("state"),
    draining: row.get_name("draining"),
    provider_mode: row.get_name("provider_mode"),
    windows_provider: row.get_name("windows_provider"),
    idle_since_ms: row.get_name("idle_since_ms"),
    paused: row.get_name("paused"),
    isolation_revision: row.get_name("isolation_revision"),
    settings: { encoded: row.get_name("config_json"), },
    environment_protocol: row.get_name("environment_protocol"),
    prepared_environments_json: row.get_name("prepared_environments_json"),
    applied_revision: row.get_name("applied_revision"),
  }
}

///|
pub async fn provider_exists(
  tx : @database.DbTransaction,
  name : String,
  hash : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_provider
    #|WHERE (name = $1 AND revoked = FALSE)
    #|  OR token_hash = $2
    #|LIMIT 1
  tx.query_opt(sql, params=[name, hash]).map(_ => ())
}

///|
pub async fn provider_token_conflict(
  tx : @database.DbTransaction,
  hash : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE token_hash = $1
    #|UNION
    #|SELECT id
    #|FROM pipeline_worker
    #|WHERE token_hash = $2
    #|UNION
    #|SELECT id
    #|FROM pipeline_provider
    #|WHERE registration_hash = $3
  tx.query_opt(sql, params=[hash, hash, hash]).map(_ => ())
}

///|
pub async fn insert_provider(
  tx : @database.DbTransaction,
  name : String,
  hash : String,
  scope : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider (name, token_hash, repository_scope)
    #|VALUES ($1, $2, $3)
    #|RETURNING id
  tx.query_one(sql, params=[name, hash, scope]).get_name("id")
}

///|
pub async fn add_label(
  tx : @database.DbTransaction,
  id : Int64,
  label : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider_label (provider_id, label)
    #|VALUES ($1, $2)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[id, label])
}

///|
pub async fn add_repository(
  tx : @database.DbTransaction,
  id : Int64,
  repository_id : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider_repository (provider_id, repository_id)
    #|VALUES ($1, $2)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[id, repository_id.0])
}

///|
pub async fn provider_by_id(
  tx : @database.DbTransaction,
  id : Int64,
) -> ProviderRecord {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider
    #|WHERE id = $1 FOR UPDATE
  decode_provider(tx.query_one(sql, params=[id]))
}

///|
pub async fn configured_provider(
  tx : @database.DbTransaction,
  id : Int64,
) -> ProviderRecord? {
  let sql =
    // language = SQL
    $|\{select_pipeline_provider_sql}
    #|FOR UPDATE
  tx.query_opt(sql, params=[id]).map(decode_provider)
}

///|
pub async fn clear_labels(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_provider_label
    #|WHERE provider_id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn expire_provider_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE provider_id = $2
    #|  AND status <> 'completed'
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_job_label required
    #|    LEFT JOIN pipeline_job_environment pinned ON pinned.job_id = required.job_id
    #|    WHERE required.job_id = pipeline_job_attempt.job_id
    #|      AND NOT EXISTS (
    #|        SELECT 1
    #|        FROM pipeline_provider_label current
    #|        WHERE current.provider_id = pipeline_job_attempt.provider_id
    #|          AND current.label = required.label
    #|          AND (
    #|            pinned.job_id IS NULL
    #|            OR (
    #|              current.label NOT LIKE 'ubuntu-%'
    #|              AND current.label NOT LIKE 'debian-%'
    #|              AND current.label NOT IN ('x64', 'arm64')
    #|            )
    #|          )
    #|      )
    #|      AND (
    #|        pinned.job_id IS NULL
    #|        OR (
    #|          required.label NOT IN (
    #|            (pinned.environment_json::jsonb ->> 'name'),
    #|            (pinned.environment_json::jsonb ->> 'selector'),
    #|            (pinned.environment_json::jsonb ->> 'architecture')
    #|          )
    #|          AND NOT EXISTS (
    #|            SELECT 1
    #|            FROM jsonb_array_elements_text(
    #|              CASE jsonb_typeof(pinned.environment_json::jsonb -> 'labels')
    #|                WHEN 'array' THEN pinned.environment_json::jsonb -> 'labels'
    #|                WHEN 'object' THEN jsonb_path_query_array(pinned.environment_json::jsonb -> 'labels', '$.*')
    #|                ELSE '[]'::jsonb
    #|              END
    #|            ) own
    #|            WHERE own.value = required.label
    #|          )
    #|        )
    #|      )
    #|  )
  tx.execute(sql, params=[now, id])
}

///|
pub async fn provider_named(
  tx : @database.DbTransaction,
  name : String,
) -> ProviderRecord? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider
    #|WHERE name = $1
    #|  AND revoked = FALSE FOR UPDATE
  tx.query_opt(sql, params=[name]).map(decode_provider)
}

///|
pub async fn new_provider_conflict(
  tx : @database.DbTransaction,
  hash : String,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM pipeline_provider
    #|WHERE token_hash = $1
    #|  OR registration_hash = $2
    #|UNION
    #|SELECT id
    #|FROM pipeline_job_attempt
    #|WHERE token_hash = $3
    #|UNION
    #|SELECT id
    #|FROM pipeline_worker
    #|WHERE token_hash = $4
  tx.query_opt(sql, params=[hash, hash, hash, hash]).map(_ => ())
}

///|
pub async fn ensure_provider(
  tx : @database.DbTransaction,
  name : String,
  hash : String,
) -> ProviderRecord {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_provider (name, token_hash)
    #|VALUES ($1, $2)
    #|RETURNING *
  decode_provider(tx.query_one(sql, params=[name, hash]))
}

///|
pub async fn ensure_scope(
  tx : @database.DbTransaction,
  scope : String,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET repository_scope = $1
    #|WHERE id = $2
  tx.execute(sql, params=[scope, id])
}

///|
pub async fn clear_provider_repositories(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_provider_repository
    #|WHERE provider_id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn all_providers(
  client : @database.Database,
) -> Array[ProviderRecord] {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider
    #|ORDER BY id
  client.query_all(sql).map(decode_provider)
}

///|
pub async fn provider_by_token(
  tx : @database.DbReadSnapshot,
  hash : String,
) -> ProviderRecord? {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_provider
    #|WHERE token_hash = $1
    #|  AND revoked = FALSE
  tx.query_opt(sql, params=[hash]).map(decode_provider)
}

///|
pub async fn pause_provider(
  client : @database.Database,
  paused : Bool,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET paused = $1
    #|WHERE id = $2
    #|  AND revoked = FALSE
  client.execute(sql, params=[paused, id])
}

///|
pub async fn revoke_provider(tx : @database.DbTransaction, id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_provider
    #|SET revoked = TRUE
    #|WHERE id = $1
  tx.execute(sql, params=[id])
}

///|
pub async fn cancel_revoked_attempts(
  tx : @database.DbTransaction,
  now : Int64,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_job_attempt
    #|SET cancel_at_ms = COALESCE(cancel_at_ms, $1)
    #|WHERE provider_id = $2
    #|  AND status <> 'completed'
  tx.execute(sql, params=[now, id])
}

///|
pub async fn active_provider(
  client : @database.Database,
  id : Int64,
) -> ProviderRecord? {
  client
  .query_opt(select_pipeline_provider_sql, params=[id])
  .map(decode_provider)
}

///|
let select_pipeline_provider_repository_sql : String =
  // language = SQL
  #|SELECT t.name_key AS owner, r.name
  #|FROM pipeline_provider_repository g
  #|JOIN repository r ON r.id = g.repository_id
  #|JOIN team t ON t.id = r.team_id
  #|WHERE g.provider_id = $1
  #|ORDER BY t.name_key, r.name

///|
pub async fn provider_repositories_tx(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[String] {
  tx
  .query_all(select_pipeline_provider_repository_sql, params=[id])
  .map(repo => {
    let owner : String = repo.get_name("owner")
    let name : String = repo.get_name("name")
    owner + "/" + name
  })
}

///|
let select_pipeline_provider_label_sql : String =
  // language = SQL
  #|SELECT label
  #|FROM pipeline_provider_label
  #|WHERE provider_id = $1
  #|ORDER BY label

///|
pub async fn provider_labels_tx(
  tx : @database.DbTransaction,
  id : Int64,
) -> Array[String] {
  tx
  .query_all(select_pipeline_provider_label_sql, params=[id])
  .map(label => label.get_name("label"))
}

///|
pub async fn provider_repositories_client(
  client : @database.Database,
  id : Int64,
) -> Array[String] {
  client
  .query_all(select_pipeline_provider_repository_sql, params=[id])
  .map(repo => {
    let owner : String = repo.get_name("owner")
    let name : String = repo.get_name("name")
    owner + "/" + name
  })
}

///|
pub async fn provider_labels_client(
  client : @database.Database,
  id : Int64,
) -> Array[String] {
  client
  .query_all(select_pipeline_provider_label_sql, params=[id])
  .map(label => label.get_name("label"))
}
