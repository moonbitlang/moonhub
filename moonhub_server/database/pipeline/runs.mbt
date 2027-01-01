///|
pub struct ScheduleActor {
  actor_id : @ids.UserId
}

///|
fn decode_schedule_actor(row : @pgclient.Row) -> ScheduleActor raise {
  { actor_id: @ids.Id::new(row.get_name("actor_id")), }
}

///|
pub async fn schedule_actor(
  c : @database.Database,
  id : @ids.RepositoryId,
) -> ScheduleActor? {
  let sql =
    // language = SQL
    #|SELECT actor_id
    #|FROM pipeline_schedule_config
    #|WHERE repository_id = $1
    #|  AND enabled = TRUE
  c.query_opt(sql, params=[id.0]).map(decode_schedule_actor)
}

///|
pub struct ScheduledRun {
  number : @ids.RunNumber
}

///|
fn decode_scheduled_run(row : @pgclient.Row) -> ScheduledRun raise {
  { number: @ids.Id::new(row.get_name("number")), }
}

///|
pub async fn scheduled_run(
  c : @database.Database,
  id : @ids.RepositoryId,
  workflow_path : String,
  scheduled_minute : Int64,
) -> ScheduledRun? {
  let sql =
    // language = SQL
    #|SELECT r.*
    #|FROM pipeline_schedule_tick t
    #|JOIN pipeline_run r ON r.id = t.run_id
    #|WHERE t.repository_id = $1
    #|  AND t.workflow_path = $2
    #|  AND t.minute = $3
  c
  .query_opt(sql, params=[id.0, workflow_path, scheduled_minute])
  .map(decode_scheduled_run)
}

///|
pub async fn current_schedule(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  source_id : @ids.UserId,
  team_id : Int64,
  branch : String,
  schedule_revision : Int64,
  scheduled_minute : Int64,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT s.repository_id
    #|FROM pipeline_schedule_config s
    #|JOIN repository r ON r.id = s.repository_id
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN "user" u ON u.id = s.actor_id
    #|LEFT JOIN organization_member om ON om.organization_id = n.organization_id
    #|  AND om.user_id = u.id
    #|WHERE s.repository_id = $1
    #|  AND s.enabled = TRUE
    #|  AND s.actor_id = $2
    #|  AND u.status = 'active'
    #|  AND (u.is_site_admin = TRUE OR (n.kind = 'user' AND n.user_id = u.id) OR om.role IN ('owner', 'admin'))
    #|  AND r.ready = TRUE
    #|  AND r.namespace_id = $3
    #|  AND r.default_branch = $4
    #|  AND s.scan_revision = $5
    #|  AND (
    #|    s.polled_minute < $6
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM pipeline_schedule_retry f
    #|      WHERE f.repository_id = s.repository_id
    #|        AND f.minute = $7
    #|    )
    #|  )
  tx
  .query_opt(sql, params=[
    id.0,
    source_id.0,
    team_id,
    branch,
    schedule_revision,
    scheduled_minute,
    scheduled_minute,
  ])
  .map(_ => ())
}

///|
pub async fn available_runner_group(
  tx : @database.DbTransaction,
  group : String,
  id : @ids.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT g.id
    #|FROM pipeline_runner_group g
    #|JOIN pipeline_runner_group_repository r ON r.group_id = g.id
    #|WHERE g.name = $1
    #|  AND r.repository_id = $2
  tx.query_opt(sql, params=[group, id.0]).map(_ => ())
}

///|
pub async fn record_schedule(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  workflow_path : String,
  scheduled_minute : Int64,
  source_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_schedule_tick (repository_id, workflow_path, minute, run_id)
    #|VALUES ($1, $2, $3, $4)
  tx.execute(sql, params=[id.0, workflow_path, scheduled_minute, source_id.0])
}

///|
pub async fn copy_environments(
  tx : @database.DbTransaction,
  id : @ids.RunId,
  source_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_job_environment (job_id, environment_json)
    #|SELECT current.id, pinned.environment_json
    #|FROM pipeline_job current
    #|JOIN pipeline_job old ON old.job_key = current.job_key
    #|JOIN pipeline_job_environment pinned ON pinned.job_id = old.id
    #|WHERE current.run_id = $1
    #|  AND old.run_id = $2
  tx.execute(sql, params=[id.0, source_id.0])
}

///|
pub async fn retired_rerun_label(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> String? {
  let sql =
    #|SELECT COALESCE(l.label, 'ubuntu-22.04') AS label
    #|FROM pipeline_job j
    #|LEFT JOIN pipeline_job_label l ON l.job_id = j.id
    #|  AND l.label IN ('ubuntu-22.04', 'ubuntu-22.04-arm', 'windows-2022')
    #|WHERE j.run_id = $1 AND j.status <> 'completed'
    #|  AND (
    #|    l.label IS NOT NULL
    #|    OR EXISTS (
    #|      SELECT 1 FROM pipeline_job_saved_runner_image e
    #|      WHERE e.job_id = j.id AND e.environment_json::jsonb ->> 'selector' = 'ubuntu-22.04'
    #|    )
    #|  )
    #|ORDER BY j.id, l.label
    #|LIMIT 1
  tx.query_opt(sql, params=[run_id.0]).map(row => row.get_name("label"))
}
