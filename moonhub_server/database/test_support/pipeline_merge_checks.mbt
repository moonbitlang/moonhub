///|
pub async fn poll_merge_checks_now(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET comparison_poll_after = 0,
    #|  checks_poll_after = 0
  client.execute(sql)
}

///|
pub async fn cancellation_requested(
  client : @database.Database,
  old_run_id : @ids.RunId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT cancel_requested
    #|FROM pipeline_run
    #|WHERE id = $1
  client.query_one(sql, params=[old_run_id.0]).get_name("cancel_requested")
}

///|
pub async fn succeed_run(
  client : @database.Database,
  old_run_id : @ids.RunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE pipeline_run
    #|SET status = 'completed',
    #|  conclusion = 'success'
    #|WHERE id = $1
  client.execute(sql, params=[old_run_id.0])
}

///|
pub struct MergePollDeadlineRow {
  checks_poll_after : Int64
  now : Int64
}

///|
pub async fn merge_poll_deadline(
  client : @database.Database,
  mr_id : Int64,
) -> MergePollDeadlineRow {
  let sql =
    // language = SQL
    #|SELECT checks_poll_after, floor(extract(epoch FROM clock_timestamp()))::bigint AS now
    #|FROM merge_request
    #|WHERE id = $1
  let row = client.query_one(sql, params=[mr_id])
  {
    checks_poll_after: row.get_name("checks_poll_after"),
    now: row.get_name("now"),
  }
}

///|
pub async fn reset_check_poll(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET checks_poll_after = 0
    #|WHERE id = $1
  client.execute(sql, params=[mr_id])
}

///|
pub async fn check_poll_time(
  client : @database.Database,
  mr_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT checks_poll_after
    #|FROM merge_request
    #|WHERE id = $1
  client.query_one(sql, params=[mr_id]).get_name("checks_poll_after")
}

///|
pub async fn seed_pending_check(
  client : @database.Database,
  mr_id : Int64,
  mr_version : Int64,
  mr_check_generation : Int64,
  path : String,
  state : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_check (merge_request_id, range_activity_id, generation, workflow_path, state, automatic)
    #|VALUES ($1, $2, $3, $4, $5, TRUE)
  client.execute(sql, params=[
    mr_id, mr_version, mr_check_generation, path, state,
  ])
}

///|
pub async fn mark_branches_unavailable(
  client : @database.Database,
  mr_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_request
    #|SET
    #|  comparison_state = 'branches_unavailable',
    #|  comparison_processed = comparison_requested
    #|WHERE id = $1
  client.execute(sql, params=[mr_id])
}

///|
pub async fn merge_check_id(
  client : @database.DbTransaction,
  mr_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM merge_check
    #|WHERE merge_request_id = $1
  client.query_one(sql, params=[mr_id]).get_name("id")
}

///|
pub async fn seed_previous_generation_success(
  client : @database.Database,
) -> Unit {
  let sql =
    // language = SQL
    #|UPDATE merge_check
    #|SET state = 'completed',
    #|  conclusion = 'success';
    #|
    #|UPDATE merge_request
    #|SET check_generation = check_generation + 1,
    #|  checks_poll_after = 0;
  client.batch_execute(sql)
}
