///|
pub async fn release_garbage_count(client : @database.DbClient) -> Int32 {
  client.query_all("SELECT * FROM release_blob_garbage").length()
}

///|
pub async fn seed_release_webhook(
  client : @database.DbClient,
  actor_id : @ids.UserId,
) -> Int32 {
  client.execute(
    "INSERT INTO repository_webhook(repository_id,creator_id,url,secret,events,active) VALUES(1,?,'https://example.test/hook','fixture','push',1)",
    params=[actor_id],
  )
}

///|
pub async fn tag_intent_count(
  client : @database.DbClient,
  tag : String,
) -> Int32 {
  client
  .query_all("SELECT id FROM webhook_ref_intent WHERE reference=?", params=[tag])
  .length()
}

///|
pub async fn delete_release(client : @database.DbClient, r_id : Int64) -> Int32 {
  client.execute("DELETE FROM repository_release WHERE id=?", params=[r_id])
}

///|
pub async fn release_garbage_total(client : @database.DbClient) -> Int64 {
  client.query_one("SELECT count(*) n FROM release_blob_garbage").get_name("n")
}
