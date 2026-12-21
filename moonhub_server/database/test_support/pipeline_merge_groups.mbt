///|
pub async fn poll_queue_now(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE merge_queue_entry SET poll_after = 0")
}

///|
pub async fn retry_group_now(client : @database.DbClient) -> Int32 {
  client.execute("UPDATE merge_queue_group SET retry_after = 0")
}

///|
pub struct MergeRefEventsRow {
  old_sha : String
  new_sha : String
}

///|
pub async fn merge_ref_events(
  client : @database.DbClient,
) -> Array[MergeRefEventsRow] {
  client
  .query_all(
    "SELECT old_sha, new_sha FROM repository_ref_event WHERE source_key LIKE 'merge:%'",
  )
  .map(row => {
    old_sha: row.get_name("old_sha"),
    new_sha: row.get_name("new_sha"),
  })
}

///|
pub async fn merge_group_event_count(client : @database.DbClient) -> Int32 {
  client
  .query_all("SELECT id FROM webhook_event WHERE kind = 'merge_group'")
  .length()
}

///|
pub async fn expire_queue_group(
  client : @database.DbClient,
  entry_id : @ids.ResourceId,
) -> Int32 {
  client.execute(
    "UPDATE merge_queue_group SET deadline = 0 WHERE entry_id = ?",
    params=[entry_id],
  )
}

///|
pub async fn start_merge_in_transaction(
  client : @database.DbTransaction,
  candidate_candidate_sha : String,
  mr_id : Int64,
) -> Int32 {
  client.execute(
    "UPDATE merge_job SET status = 'running', result_sha = ? WHERE merge_request_id = ?",
    params=[candidate_candidate_sha, mr_id],
  )
}

///|
pub async fn set_batch_base(
  client : @database.DbTransaction,
  base : String,
  group_entry_id : @ids.ResourceId,
  position : Int64,
  last : Bool,
  entry_id : @ids.ResourceId,
) -> Int32 {
  client.execute(
    "UPDATE merge_queue_entry SET batch_base_sha = ?, batch_group_id = (SELECT id FROM merge_queue_group WHERE entry_id = ?), batch_position = ?, batch_last = ? WHERE id = ?",
    params=[base, group_entry_id, position, last, entry_id],
  )
}

///|
pub async fn seed_push_webhook(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
  actor_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO repository_webhook(repository_id, creator_id, url, secret, events) VALUES (?, ?, 'https://example.com/hook', 'fixture', 'push')",
    params=[scope_id, actor_id],
  )
}

///|
pub struct MergePushPayloadsRow {
  payload : String
}

///|
pub async fn merge_push_payloads(
  client : @database.DbClient,
) -> Array[MergePushPayloadsRow] {
  client
  .query_all(
    "SELECT payload FROM webhook_event WHERE kind = 'push' AND event_key LIKE 'merge-push:%'",
  )
  .map(row => { payload: row.get_name("payload"), })
}

///|
pub async fn merge_ref_event_count(client : @database.DbClient) -> Int32 {
  client
  .query_all(
    "SELECT id FROM repository_ref_event WHERE source_key LIKE 'merge:%'",
  )
  .length()
}
