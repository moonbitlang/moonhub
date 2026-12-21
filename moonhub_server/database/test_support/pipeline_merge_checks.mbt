///|
pub async fn poll_merge_checks_now(client : @database.DbClient) -> Int32 {
  client.execute(
    "UPDATE merge_request SET comparison_poll_after = 0, checks_poll_after = 0",
  )
}

///|
pub async fn cancellation_requested(
  client : @database.DbClient,
  old_run_id : @ids.RunId,
) -> Bool {
  client
  .query_one("SELECT cancel_requested FROM pipeline_run WHERE id = ?", params=[
    old_run_id,
  ])
  .get_name("cancel_requested")
}

///|
pub async fn succeed_run(
  client : @database.DbClient,
  old_run_id : @ids.RunId,
) -> Int32 {
  client.execute(
    "UPDATE pipeline_run SET status = 'completed', conclusion = 'success' WHERE id = ?",
    params=[old_run_id],
  )
}

///|
pub struct MergePollDeadlineRow {
  checks_poll_after : Int64
  now : Int64
}

///|
pub async fn merge_poll_deadline(
  client : @database.DbClient,
  mr_id : Int64,
) -> MergePollDeadlineRow {
  let row = client.query_one(
    "SELECT checks_poll_after, CAST(strftime('%s', 'now') AS BIGINT) AS now FROM merge_request WHERE id = ?",
    params=[mr_id],
  )
  {
    checks_poll_after: row.get_name("checks_poll_after"),
    now: row.get_name("now"),
  }
}

///|
pub async fn reset_check_poll(
  client : @database.DbClient,
  mr_id : Int64,
) -> Int32 {
  client.execute("UPDATE merge_request SET checks_poll_after=0 WHERE id=?", params=[
    mr_id,
  ])
}

///|
pub async fn check_poll_time(
  client : @database.DbClient,
  mr_id : Int64,
) -> Int64 {
  client
  .query_one("SELECT checks_poll_after FROM merge_request WHERE id = ?", params=[
    mr_id,
  ])
  .get_name("checks_poll_after")
}

///|
pub async fn seed_pending_check(
  client : @database.DbClient,
  mr_id : Int64,
  mr_version : Int64,
  mr_check_generation : Int64,
  path : String,
  state : String,
) -> Int32 {
  client.execute(
    "INSERT INTO merge_check (merge_request_id, version, generation, workflow_path, state, automatic) VALUES (?, ?, ?, ?, ?, 1)",
    params=[mr_id, mr_version, mr_check_generation, path, state],
  )
}

///|
pub async fn mark_branches_unavailable(
  client : @database.DbClient,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_request SET comparison_state = 'branches_unavailable', comparison_processed = comparison_requested WHERE id = ?",
    params=[mr_id],
  )
}

///|
pub async fn demote_team_member(
  client : @database.DbClient,
  scope_team_id : Int64,
  actor_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "UPDATE team_member SET role = 'member' WHERE team_id = ? AND user_id = ?",
    params=[scope_team_id, actor_id],
  )
}

///|
pub async fn merge_check_id(
  client : @database.DbTransaction,
  mr_id : Int64,
) -> Int64 {
  client
  .query_one("SELECT id FROM merge_check WHERE merge_request_id = ?", params=[
    mr_id,
  ])
  .get_name("id")
}

///|
pub async fn finish_checks_without_view(client : @database.DbClient) -> Unit {
  client.batch_execute(
    (
      #|UPDATE merge_check SET state='completed',conclusion='success';
      #|DROP VIEW pipeline_current_run CASCADE;
      #|UPDATE moonhub_schema SET version=78;
    ),
  )
}
