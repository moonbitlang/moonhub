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
  c : @database.DbClient,
  id : @ids.RepositoryId,
) -> String {
  c
  .query_one("SELECT default_branch FROM repository WHERE id=?", params=[id])
  .get_name("default_branch")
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
  tx.execute(
    (
      #|INSERT INTO pipeline_schedule_config(repository_id,actor_id,enabled,polled_minute,rule_snapshot)
      #|VALUES(?,?,?,?,NULLIF(?,'')::jsonb) ON CONFLICT(repository_id) DO UPDATE SET
      #|actor_id=excluded.actor_id,enabled=excluded.enabled,last_error='',last_scan_ms=0,
      #|scan_revision=pipeline_schedule_config.scan_revision+1,
      #|polled_minute=excluded.polled_minute,rule_snapshot=excluded.rule_snapshot
      #|WHERE pipeline_schedule_config.enabled<>excluded.enabled
      #|  OR pipeline_schedule_config.actor_id<>excluded.actor_id
    ),
    params=[id, source_id, enabled, previous_minute, encode_snapshot(baseline)],
  )
}

///|
pub async fn clear_retries(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
) -> Int32 {
  tx.execute("DELETE FROM pipeline_schedule_retry WHERE repository_id=?", params=[
    id,
  ])
}

///|
pub async fn reset_schedule(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  earliest : Int64,
) -> Int32 {
  tx.execute(
    (
      #|UPDATE pipeline_schedule_config SET last_error='' WHERE repository_id=?
      #|AND NOT EXISTS (SELECT 1 FROM pipeline_schedule_retry WHERE repository_id=? AND minute>=?)
    ),
    params=[id, id, earliest],
  )
}

///|
pub struct ScheduleStatus {
  enabled : Bool
  last_error : String
}

///|
fn decode_schedule_status(row : @database.DbRow) -> ScheduleStatus raise {
  { enabled: row.get_name("enabled"), last_error: row.get_name("last_error"), }
}

///|
pub async fn schedule_status(
  c : @database.DbClient,
  id : @ids.RepositoryId,
) -> ScheduleStatus? {
  c
  .query_opt(
    "SELECT enabled,last_error FROM pipeline_schedule_config WHERE repository_id=?",
    params=[id],
  )
  .map(decode_schedule_status)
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
fn decode_due_schedule(row : @database.DbRow) -> DueSchedule raise {
  {
    owner: row.get_name("owner"),
    name: row.get_name("name"),
    repository_id: row.get_name("repository_id"),
    actor_id: row.get_name("actor_id"),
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
  c : @database.DbClient,
  minute : Int64,
  earliest : Int64,
) -> Array[DueSchedule] {
  c
  .query_all(
    (
      #|SELECT s.repository_id,s.actor_id,s.polled_minute,s.scan_revision,s.last_error,
      #|  s.rule_snapshot::text AS saved_rules,r.default_branch,r.name,t.name_key owner,u.name_key actor
      #|FROM pipeline_schedule_config s JOIN repository r ON r.id=s.repository_id
      #|JOIN team t ON t.id=r.team_id JOIN "user" u ON u.id=s.actor_id
      #|WHERE s.enabled=1 AND r.ready=1 AND (s.polled_minute<?
      #|  OR EXISTS (SELECT 1 FROM pipeline_schedule_retry f WHERE f.repository_id=s.repository_id AND f.minute BETWEEN ? AND ?))
      #|ORDER BY s.last_scan_ms,s.polled_minute,s.repository_id LIMIT 20
    ),
    params=[minute, earliest, minute],
  )
  .map(decode_due_schedule)
}

///|
pub struct RetryMinute {
  minute : Int64
  priv rules : String?
}

///|
fn decode_retry_minute(row : @database.DbRow) -> RetryMinute raise {
  { minute: row.get_name("minute"), rules: row.get_name("rules"), }
}

///|
pub async fn schedule_retries(
  c : @database.DbClient,
  id : @ids.RepositoryId,
  earliest : Int64,
  latest : Int64,
) -> Array[RetryMinute] {
  c
  .query_all(
    "SELECT minute,allowed_rules::text AS rules FROM pipeline_schedule_retry WHERE repository_id=? AND minute BETWEEN ? AND ? ORDER BY minute",
    params=[id, earliest, latest],
  )
  .map(decode_retry_minute)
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
  tx.execute(
    (
      #|UPDATE pipeline_schedule_config SET polled_minute=GREATEST(polled_minute,?),
      #|last_scan_ms=?,last_error=?,rule_snapshot=NULLIF(?,'')::jsonb,scan_revision=scan_revision+1
      #|WHERE repository_id=? AND enabled=1 AND actor_id=? AND scan_revision=?
      #|AND EXISTS (SELECT 1 FROM repository r JOIN team t ON t.id=r.team_id
      #|  WHERE r.id=pipeline_schedule_config.repository_id AND r.ready=1 AND t.name_key=? AND r.name=?)
    ),
    params=[
      minute,
      now_ms,
      error,
      encode_snapshot(rules),
      id,
      actor_id,
      revision,
      owner,
      name,
    ],
  )
}

///|
pub async fn expire_retries(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  minute : Int64,
) -> Int32 {
  tx.execute(
    "DELETE FROM pipeline_schedule_retry WHERE repository_id=? AND minute<=?",
    params=[id, minute],
  )
}

///|
pub async fn save_retry(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  due : Int64,
  rules : ScheduleSnapshot?,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_schedule_retry(repository_id,minute,allowed_rules) VALUES(?,?,NULLIF(?,'')::jsonb)",
    params=[id, due, encode_snapshot(rules)],
  )
}
