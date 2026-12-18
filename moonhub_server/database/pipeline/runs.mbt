///|
pub struct ScheduleActor {
  actor_id : @ids.UserId
}

///|
fn decode_schedule_actor(row : @database.DbRow) -> ScheduleActor raise {
  { actor_id: row.get_name("actor_id"), }
}

///|
pub async fn schedule_actor(
  c : @database.DbClient,
  id : @ids.RepositoryId,
) -> ScheduleActor? {
  c
  .query_opt(
    "SELECT actor_id FROM pipeline_schedule_config WHERE repository_id=? AND enabled=1",
    params=[id],
  )
  .map(decode_schedule_actor)
}

///|
pub struct ScheduledRun {
  number : @ids.RunNumber
}

///|
fn decode_scheduled_run(row : @database.DbRow) -> ScheduledRun raise {
  { number: row.get_name("number"), }
}

///|
pub async fn scheduled_run(
  c : @database.DbClient,
  id : @ids.RepositoryId,
  workflow_path : String,
  scheduled_minute : Int64,
) -> ScheduledRun? {
  c
  .query_opt(
    "SELECT r.* FROM pipeline_schedule_tick t JOIN pipeline_run r ON r.id=t.run_id WHERE t.repository_id=? AND t.workflow_path=? AND t.minute=?",
    params=[id, workflow_path, scheduled_minute],
  )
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
  tx
  .query_opt(
    (
      #|SELECT s.repository_id FROM pipeline_schedule_config s
      #|JOIN repository r ON r.id=s.repository_id
      #|JOIN "user" u ON u.id=s.actor_id
      #|LEFT JOIN team_member tm ON tm.team_id=r.team_id AND tm.user_id=u.id
      #|WHERE s.repository_id=? AND s.enabled=1 AND s.actor_id=?
      #|AND u.status='active' AND (u.is_site_admin=1 OR tm.role IN ('owner','admin'))
      #|AND r.ready=1 AND r.team_id=? AND r.default_branch=? AND s.scan_revision=?
      #|AND (s.polled_minute<? OR EXISTS (SELECT 1 FROM pipeline_schedule_retry f
      #|  WHERE f.repository_id=s.repository_id AND f.minute=?))
    ),
    params=[
      id, source_id, team_id, branch, schedule_revision, scheduled_minute, scheduled_minute,
    ],
  )
  .map(_ => ())
}

///|
pub async fn available_runner_group(
  tx : @database.DbTransaction,
  group : String,
  id : @ids.RepositoryId,
) -> Unit? {
  tx
  .query_opt(
    "SELECT g.id FROM pipeline_runner_group g JOIN pipeline_runner_group_repository r ON r.group_id=g.id WHERE g.name=? AND r.repository_id=?",
    params=[group, id],
  )
  .map(_ => ())
}

///|
pub async fn record_schedule(
  tx : @database.DbTransaction,
  id : @ids.RepositoryId,
  workflow_path : String,
  scheduled_minute : Int64,
  source_id : @ids.RunId,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_schedule_tick(repository_id,workflow_path,minute,run_id) VALUES(?,?,?,?)",
    params=[id, workflow_path, scheduled_minute, source_id],
  )
}

///|
pub async fn copy_environments(
  tx : @database.DbTransaction,
  id : @ids.RunId,
  source_id : @ids.RunId,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_job_environment(job_id,environment_json) SELECT current.id,pinned.environment_json FROM pipeline_job current JOIN pipeline_job old ON old.job_key=current.job_key JOIN pipeline_job_environment pinned ON pinned.job_id=old.id WHERE current.run_id=? AND old.run_id=?",
    params=[id, source_id],
  )
}
