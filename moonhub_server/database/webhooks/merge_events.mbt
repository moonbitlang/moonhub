///|
pub async fn group_timestamp(client : @database.Database) -> String {
  client
  .query_one(
    "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS occurred_at",
  )
  .get_name("occurred_at")
}

///|
pub async fn publish_group_event(
  client : @database.Database,
  id : @domain.RepositoryId,
  event_key : String,
  payload : @database.MergeGroupEvent,
) -> Int32 {
  client.execute(
    "INSERT INTO webhook_event(repository_id, event_key, kind, payload) VALUES ($1, $2, 'merge_group', $3) ON CONFLICT DO NOTHING",
    params=[id.0, event_key, ToJson::to_json(payload).stringify()],
  )
}
