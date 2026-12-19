///|
pub async fn due_cleanup_ids(client : @database.DbClient) -> Array[String] {
  client
  .query_all(
    "SELECT id FROM attachment_file_garbage WHERE next_attempt_at<=datetime('now') LIMIT 100",
  )
  .map(row => row.get_name("id"))
}

///|
pub async fn finish_cleanup(client : @database.DbClient, id : String) -> Unit {
  ignore(
    client.execute("DELETE FROM attachment_file_garbage WHERE id=?", params=[id]),
  )
}

///|
pub async fn retry_cleanup(
  client : @database.DbClient,
  message : String,
  id : String,
) -> Unit {
  ignore(
    client.execute(
      "UPDATE attachment_file_garbage SET attempts=attempts+1,last_error=?,next_attempt_at=datetime('now','+1 minute') WHERE id=?",
      params=[message, id],
    ),
  )
}
