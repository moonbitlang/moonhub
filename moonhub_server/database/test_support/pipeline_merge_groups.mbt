///|
pub async fn poll_queue_now(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET poll_after = 0
  client.execute(sql)
}

///|
pub async fn retry_group_now(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET retry_after = 0
  client.execute(sql)
}

///|
pub struct MergeRefEventsRow {
  old_sha : String
  new_sha : String
}

///|
pub async fn merge_ref_events(
  client : @database.Database,
) -> Array[MergeRefEventsRow] {
  let sql =
    // language = SQL
    #|SELECT old_sha, new_sha
    #|FROM repository_ref_event
    #|WHERE source_key LIKE 'merge:%'
  client
  .query_all(sql)
  .map(row => {
    old_sha: row.get_name("old_sha"),
    new_sha: row.get_name("new_sha"),
  })
}

///|
pub async fn merge_group_event_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM webhook_event
    #|WHERE kind = 'merge_group'
  client.query_all(sql).length()
}

///|
pub async fn expire_queue_group(
  client : @database.Database,
  entry_id : @ids.ResourceId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_queue_group
    #|SET deadline = 0
    #|WHERE entry_id = $1
  client.execute(sql, params=[entry_id.0])
}

///|
pub async fn start_merge_in_transaction(
  client : @database.DbTransaction,
  candidate_candidate_sha : String,
  mr_id : Int64,
) -> Int32 {
  client.execute(update_merge_job_sql, params=[candidate_candidate_sha, mr_id])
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
  let sql =
    // language = SQL
    #|UPDATE merge_queue_entry
    #|SET
    #|  batch_base_sha = $1,
    #|  batch_group_id = (
    #|    SELECT id
    #|    FROM merge_queue_group
    #|    WHERE entry_id = $2
    #|  ),
    #|  batch_position = $3,
    #|  batch_last = $4
    #|WHERE id = $5
  client.execute(sql, params=[
    base,
    group_entry_id.0,
    position,
    last,
    entry_id.0,
  ])
}

///|
pub async fn seed_push_webhook(
  client : @database.DbTransaction,
  scope_id : @ids.RepositoryId,
  actor_id : @ids.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_webhook (repository_id, creator_id, url, secret, events)
    #|VALUES ($1, $2, 'https://example.com/hook', 'fixture', 'push')
  client.execute(sql, params=[scope_id.0, actor_id.0])
}

///|
pub struct MergePushPayloadsRow {
  payload : String
}

///|
pub async fn merge_push_payloads(
  client : @database.Database,
) -> Array[MergePushPayloadsRow] {
  let sql =
    // language = SQL
    #|SELECT payload
    #|FROM webhook_event
    #|WHERE kind = 'push'
    #|  AND event_key LIKE 'merge-push:%'
  client.query_all(sql).map(row => { payload: row.get_name("payload"), })
}

///|
pub async fn merge_ref_event_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM repository_ref_event
    #|WHERE source_key LIKE 'merge:%'
  client.query_all(sql).length()
}
