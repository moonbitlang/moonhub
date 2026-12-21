///|
pub async fn set_pipeline_branch(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET default_branch='pipeline' WHERE id=1")
}

///|
pub async fn reset_schedule_poll(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE pipeline_schedule_config SET polled_minute=-1")
}

///|
pub async fn set_all_pipeline_branches(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET default_branch='pipeline'")
}

///|
pub struct ScheduleTicksRow {
  minute : Int64
}

///|
pub async fn schedule_ticks(
  client : @database.DbClient,
) -> Array[ScheduleTicksRow] {
  client
  .query_all("SELECT minute FROM pipeline_schedule_tick")
  .map(row => { minute: row.get_name("minute"), })
}

///|
pub struct OrderedTicksRow {
  minute : Int64
}

///|
pub async fn ordered_ticks(
  client : @database.DbClient,
) -> Array[OrderedTicksRow] {
  client
  .query_all("SELECT minute FROM pipeline_schedule_tick ORDER BY minute")
  .map(row => { minute: row.get_name("minute"), })
}

///|
pub async fn retry_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT minute FROM pipeline_schedule_retry").length()
}

///|
pub async fn demote_scheduler(
  client : @database.DbClient,
  actor_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "UPDATE team_member SET role='member' WHERE team_id=1 AND user_id=?",
    params=[actor_id],
  )
}

///|
pub async fn schedule_tick_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM pipeline_schedule_tick").length()
}

///|
pub async fn restore_scheduler(
  client : @database.DbClient,
  actor_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "UPDATE team_member SET role='owner' WHERE team_id=1 AND user_id=?",
    params=[actor_id],
  )
}

///|
pub async fn change_default_branch(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE repository SET default_branch='changed' WHERE id=1")
}

///|
pub async fn reject_schedule_minute(
  client : @database.DbClient,
  minute : Int64,
) -> Unit {
  client.batch_execute(
    "ALTER TABLE pipeline_schedule_tick ADD CONSTRAINT fail_one CHECK (minute<>\{minute})",
  )
}

///|
pub async fn scheduled_minute(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT minute FROM pipeline_schedule_tick")
  .get_name("minute")
}

///|
pub async fn retry_minute(client : @database.DbClient) -> Int64 {
  client
  .query_one("SELECT minute FROM pipeline_schedule_retry")
  .get_name("minute")
}

///|
pub async fn allow_schedule_minutes(client : @database.DbClient) -> Unit {
  client.batch_execute(
    "ALTER TABLE pipeline_schedule_tick DROP CONSTRAINT fail_one",
  )
}

///|
pub struct ScheduleProgressRow {
  scan_revision : Int64
  polled_minute : Int64
}

///|
pub async fn schedule_progress(
  client : @database.DbClient,
) -> ScheduleProgressRow {
  let row = client.query_one(
    "SELECT scan_revision,polled_minute FROM pipeline_schedule_config",
  )
  {
    scan_revision: row.get_name("scan_revision"),
    polled_minute: row.get_name("polled_minute"),
  }
}
