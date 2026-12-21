///|
pub async fn due_cleanup_ids(client : @database.Database) -> Array[String] {
  client
  .query_all(
    "SELECT id FROM attachment_file_garbage WHERE next_attempt_at<=datetime('now') LIMIT 100",
  )
  .map(row => row.get_name("id"))
}

///|
pub async fn finish_cleanup(client : @database.Database, id : String) -> Unit {
  ignore(
    client.execute("DELETE FROM attachment_file_garbage WHERE id=$1", params=[
      id,
    ]),
  )
}

///|
pub async fn retry_cleanup(
  client : @database.Database,
  message : String,
  id : String,
) -> Unit {
  ignore(
    client.execute(
      "UPDATE attachment_file_garbage SET attempts=attempts+1,last_error=$1,next_attempt_at=datetime('now','+1 minute') WHERE id=$2",
      params=[message, id],
    ),
  )
}
