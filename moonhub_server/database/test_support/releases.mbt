///|
pub async fn release_garbage_count(client : @database.Database) -> Int32 {
  client.query_all("SELECT * FROM release_blob_garbage").length()
}

///|
pub async fn seed_release_webhook(
  client : @database.Database,
  actor_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO repository_webhook(repository_id,creator_id,url,secret,events,active) VALUES(1,$1,'https://example.test/hook','fixture','push',TRUE)",
    params=[actor_id.0],
  )
}

///|
pub async fn tag_intent_count(
  client : @database.Database,
  tag : String,
) -> Int32 {
  client
  .query_all("SELECT id FROM webhook_ref_intent WHERE reference=$1", params=[
    tag,
  ])
  .length()
}

///|
pub async fn delete_release(client : @database.Database, r_id : Int64) -> Int32 {
  client.execute("DELETE FROM repository_release WHERE id=$1", params=[r_id])
}

///|
pub async fn release_garbage_total(client : @database.Database) -> Int64 {
  client.query_one("SELECT count(*) n FROM release_blob_garbage").get_name("n")
}
