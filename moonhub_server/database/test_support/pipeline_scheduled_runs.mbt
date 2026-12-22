///|
pub async fn set_pipeline_branch(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET default_branch = 'pipeline'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn reset_schedule_poll(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_schedule_config
    #|SET polled_minute = -1
  client.execute(sql)
}

///|
pub async fn set_all_pipeline_branches(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET default_branch = 'pipeline'
  client.execute(sql)
}

///|
pub struct ScheduleTicksRow {
  minute : Int64
}

///|
let select_pipeline_schedule_tick_sql : String =
  // language = SQL
  #|SELECT minute
  #|FROM pipeline_schedule_tick

///|
pub async fn schedule_ticks(
  client : @database.Database,
) -> Array[ScheduleTicksRow] {
  client
  .query_all(select_pipeline_schedule_tick_sql)
  .map(row => { minute: row.get_name("minute"), })
}

///|
pub struct OrderedTicksRow {
  minute : Int64
}

///|
pub async fn ordered_ticks(
  client : @database.Database,
) -> Array[OrderedTicksRow] {
  let sql =
    // language = SQL
    #|SELECT minute
    #|FROM pipeline_schedule_tick
    #|ORDER BY minute
  client.query_all(sql).map(row => { minute: row.get_name("minute"), })
}

///|
let select_pipeline_schedule_retry_sql : String =
  // language = SQL
  #|SELECT minute
  #|FROM pipeline_schedule_retry

///|
pub async fn retry_count(client : @database.Database) -> Int32 {
  client.query_all(select_pipeline_schedule_retry_sql).length()
}

///|
pub async fn schedule_tick_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM pipeline_schedule_tick
  client.query_all(sql).length()
}

///|
pub async fn change_default_branch(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE repository
    #|SET default_branch = 'changed'
    #|WHERE id = 1
  client.execute(sql)
}

///|
pub async fn reject_schedule_minute(
  client : @database.Database,
  minute : Int64,
) -> Unit {
  let sql =
    // language = SQL
    $|ALTER TABLE pipeline_schedule_tick ADD CONSTRAINT fail_one CHECK (minute <> \{minute})
  client.batch_execute(sql)
}

///|
pub async fn scheduled_minute(client : @database.Database) -> Int64 {
  client.query_one(select_pipeline_schedule_tick_sql).get_name("minute")
}

///|
pub async fn retry_minute(client : @database.Database) -> Int64 {
  client.query_one(select_pipeline_schedule_retry_sql).get_name("minute")
}

///|
pub async fn allow_schedule_minutes(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|ALTER TABLE pipeline_schedule_tick DROP CONSTRAINT fail_one
  client.batch_execute(sql)
}

///|
pub struct ScheduleProgressRow {
  scan_revision : Int64
  polled_minute : Int64
}

///|
pub async fn schedule_progress(
  client : @database.Database,
) -> ScheduleProgressRow {
  let sql =
    // language = SQL
    #|SELECT scan_revision, polled_minute
    #|FROM pipeline_schedule_config
  let row = client.query_one(sql)
  {
    scan_revision: row.get_name("scan_revision"),
    polled_minute: row.get_name("polled_minute"),
  }
}
