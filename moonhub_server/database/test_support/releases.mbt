///|
pub async fn release_garbage_count(client : @database.Database) -> Int32 {
  // language = SQL
  let sql =
    #|SELECT *
    #|FROM release_blob_garbage
  client.query_all(sql).length()
}

///|
pub async fn seed_release_webhook(
  client : @database.Database,
  actor_id : @ids.UserId,
) -> Int32 {
  // language = SQL
  let sql =
    #|INSERT INTO repository_webhook (repository_id, creator_id, url, secret, events, active)
    #|VALUES (1, $1, 'https://example.test/hook', 'fixture', 'push', TRUE)
  client.execute(sql, params=[actor_id.0])
}

///|
pub async fn tag_intent_count(
  client : @database.Database,
  tag : String,
) -> Int32 {
  // language = SQL
  let sql =
    #|SELECT id
    #|FROM webhook_ref_intent
    #|WHERE reference = $1
  client.query_all(sql, params=[tag]).length()
}

///|
pub async fn delete_release(client : @database.Database, r_id : Int64) -> Int32 {
  // language = SQL
  let sql =
    #|DELETE FROM repository_release
    #|WHERE id = $1
  client.execute(sql, params=[r_id])
}

///|
pub async fn release_garbage_total(client : @database.Database) -> Int64 {
  // language = SQL
  let sql =
    #|SELECT count(*) n
    #|FROM release_blob_garbage
  client.query_one(sql).get_name("n")
}
