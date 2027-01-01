///|
#derive(Eq, ToJson, FromJson)
pub(all) struct ScheduleRule {
  path : String
  cron : String
  timezone : String
}

///|
#derive(ToJson, FromJson)
pub(all) struct ScheduleSnapshot {
  branch : String
  rules : Array[ScheduleRule]
}

///|
fn schedule_snapshot(raw : String?, branch : String) -> ScheduleSnapshot? raise {
  guard raw is Some(raw) else { return None }
  let saved : ScheduleSnapshot = @json.from_json(@json.parse(raw))
  if saved.branch == branch {
    Some(saved)
  } else {
    None
  }
}

///|
fn encode_snapshot(snapshot : ScheduleSnapshot?) -> String {
  snapshot.map(s => ToJson::to_json(s).stringify()).unwrap_or("")
}

///|
pub fn DueSchedule::snapshot(
  self : DueSchedule,
  branch : String,
) -> ScheduleSnapshot? raise {
  schedule_snapshot(self.saved_rules, branch)
}

///|
pub fn RetryMinute::snapshot(
  self : RetryMinute,
  branch : String,
) -> ScheduleSnapshot? raise {
  schedule_snapshot(self.rules, branch)
}

///|
pub async fn default_branch(
  c : @database.Database,
  id : @ids.RepositoryId,
) -> String {
  let sql =
    // language = SQL
    #|SELECT default_branch
    #|FROM repository
    #|WHERE id = $1
  c.query_one(sql, params=[id.0]).get_name("default_branch")
}

///|
pub async fn configure_schedule(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  source_id : @ids.UserId,
  enabled : Bool,
  previous_minute : Int64,
  baseline : ScheduleSnapshot?,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_schedule_config (repository_id, actor_id, enabled, polled_minute, rule_snapshot)
    #|VALUES ($1, $2, $3, $4, NULLIF($5, '')::jsonb)
    #|ON CONFLICT (repository_id) DO UPDATE
    #|SET
    #|  actor_id = excluded.actor_id,
    #|  enabled = excluded.enabled,
    #|  last_error = '',
    #|  last_scan_ms = 0,
    #|  scan_revision = pipeline_schedule_config.scan_revision + 1,
    #|  polled_minute = excluded.polled_minute,
    #|  rule_snapshot = excluded.rule_snapshot
    #|WHERE pipeline_schedule_config.enabled <> excluded.enabled
    #|  OR pipeline_schedule_config.actor_id <> excluded.actor_id
  tx.execute(sql, params=[
    id.0,
    source_id.0,
    enabled,
    previous_minute,
    encode_snapshot(baseline),
  ])
}

///|
pub async fn clear_retries(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_schedule_retry
    #|WHERE repository_id = $1
  tx.execute(sql, params=[id.0])
}

///|
pub async fn reset_schedule(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  earliest : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_schedule_config
    #|SET last_error = ''
    #|WHERE repository_id = $1
    #|  AND NOT EXISTS (
    #|    SELECT 1
    #|    FROM pipeline_schedule_retry
    #|    WHERE repository_id = $2
    #|      AND minute >= $3
    #|  )
  tx.execute(sql, params=[id.0, id.0, earliest])
}

///|
pub struct ScheduleStatus {
  enabled : Bool
  last_error : String
}

///|
fn decode_schedule_status(row : @pgclient.Row) -> ScheduleStatus raise {
  { enabled: row.get_name("enabled"), last_error: row.get_name("last_error"), }
}

///|
pub async fn schedule_status(
  c : @database.Database,
  id : @ids.RepositoryId,
) -> ScheduleStatus? {
  let sql =
    // language = SQL
    #|SELECT enabled, last_error
    #|FROM pipeline_schedule_config
    #|WHERE repository_id = $1
  c.query_opt(sql, params=[id.0]).map(decode_schedule_status)
}

///|
pub struct DueSchedule {
  owner : String
  name : String
  repository_id : @ids.RepositoryId
  actor_id : @ids.UserId
  polled_minute : Int64
  scan_revision : Int64
  default_branch : String
  priv saved_rules : String?
  actor : String
  last_error : String
}

///|
fn decode_due_schedule(row : @pgclient.Row) -> DueSchedule raise {
  {
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    actor_id: @ids.Id::new(row.get_name("actor_id")),
    polled_minute: row.get_name("polled_minute"),
    scan_revision: row.get_name("scan_revision"),
    default_branch: row.get_name("default_branch"),
    saved_rules: row.get_name("saved_rules"),
    actor: row.get_name("actor"),
    last_error: row.get_name("last_error"),
  }
}

///|
pub async fn due_schedules(
  c : @database.Database,
  minute : Int64,
  earliest : Int64,
) -> Array[DueSchedule] {
  let sql =
    // language = SQL
    #|SELECT
    #|  s.repository_id,
    #|  s.actor_id,
    #|  s.polled_minute,
    #|  s.scan_revision,
    #|  s.last_error,
    #|  s.rule_snapshot::text AS saved_rules,
    #|  r.default_branch,
    #|  r.name,
    #|  n.name_key owner,
    #|  u.name_key actor
    #|FROM pipeline_schedule_config s
    #|JOIN repository r ON r.id = s.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN "user" u ON u.id = s.actor_id
    #|WHERE s.enabled = TRUE
    #|  AND r.ready = TRUE
    #|  AND (
    #|    s.polled_minute < $1
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_schedule_retry f
    #|      WHERE f.repository_id = s.repository_id
    #|        AND f.minute BETWEEN $2 AND $3
    #|    )
    #|  )
    #|ORDER BY s.last_scan_ms, s.polled_minute, s.repository_id
    #|LIMIT 20
  c.query_all(sql, params=[minute, earliest, minute]).map(decode_due_schedule)
}

///|
pub struct RetryMinute {
  minute : Int64
  priv rules : String?
}

///|
fn decode_retry_minute(row : @pgclient.Row) -> RetryMinute raise {
  { minute: row.get_name("minute"), rules: row.get_name("rules"), }
}

///|
pub async fn schedule_retries(
  c : @database.Database,
  id : @ids.RepositoryId,
  earliest : Int64,
  latest : Int64,
) -> Array[RetryMinute] {
  let sql =
    // language = SQL
    #|SELECT minute, allowed_rules::text AS rules
    #|FROM pipeline_schedule_retry
    #|WHERE repository_id = $1
    #|  AND minute BETWEEN $2 AND $3
    #|ORDER BY minute
  c.query_all(sql, params=[id.0, earliest, latest]).map(decode_retry_minute)
}

///|
pub async fn advance_schedule(
  tx : @database.DbTransaction,
  minute : Int64,
  now_ms : Int64,
  error : String,
  rules : ScheduleSnapshot?,
  id : @ids.RepositoryId,
  actor_id : @ids.UserId,
  revision : Int64,
  owner : String,
  name : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_schedule_config
    #|SET
    #|  polled_minute = GREATEST(polled_minute, $1),
    #|  last_scan_ms = $2,
    #|  last_error = $3,
    #|  rule_snapshot = NULLIF($4, '')::jsonb,
    #|  scan_revision = scan_revision + 1
    #|WHERE repository_id = $5
    #|  AND enabled = TRUE
    #|  AND actor_id = $6
    #|  AND scan_revision = $7
    #|  AND EXISTS (
    #|    SELECT 1
    #|    FROM repository r
    #|    JOIN namespace n ON n.id = r.namespace_id
    #|    WHERE r.id = pipeline_schedule_config.repository_id
    #|      AND r.ready = TRUE
    #|      AND n.name_key = $8
    #|      AND r.name = $9
    #|  )
  tx.execute(sql, params=[
    minute,
    now_ms,
    error,
    encode_snapshot(rules),
    id.0,
    actor_id.0,
    revision,
    owner,
    name,
  ])
}

///|
pub async fn expire_retries(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  minute : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM pipeline_schedule_retry
    #|WHERE repository_id = $1
    #|  AND minute <= $2
  tx.execute(sql, params=[id.0, minute])
}

///|
pub async fn save_retry(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  due : Int64,
  rules : ScheduleSnapshot?,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_schedule_retry (repository_id, minute, allowed_rules)
    #|VALUES ($1, $2, NULLIF($3, '')::jsonb)
  tx.execute(sql, params=[id.0, due, encode_snapshot(rules)])
}
