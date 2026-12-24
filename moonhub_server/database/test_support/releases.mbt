///|
pub async fn release_garbage_count(client : @database.Database) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT *
    #|FROM release_blob_garbage
  client.query_all(sql).length()
}

///|
pub async fn seed_release_webhook(
  client : @database.Database,
  actor_id : @ids.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO repository_webhook (repository_id, creator_id, url, secret, events, active)
    #|VALUES (1, $1, 'https://example.test/hook', 'fixture', 'push', TRUE)
  client.execute(sql, params=[actor_id.0])
}

///|
pub async fn tag_intent_count(
  client : @database.Database,
  tag : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM webhook_ref_intent
    #|WHERE reference = $1
  client.query_all(sql, params=[tag]).length()
}

///|
pub async fn delete_release(client : @database.Database, r_id : Int64) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM repository_release
    #|WHERE id = $1
  client.execute(sql, params=[r_id])
}

///|
pub async fn release_garbage_total(client : @database.Database) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) n
    #|FROM release_blob_garbage
  client.query_one(sql).get_name("n")
}

///|
pub async fn seed_release_pages(client : @database.Database) -> Unit {
  let sql =
    // language = SQL
    #|WITH releases AS (
    #|  INSERT INTO repository_release
    #|    (id, repository_id, tag, commit_sha, source_ref, title, draft, deleted, author_id)
    #|  SELECT 9007199254740992 + n, 2, 'v' || n, repeat('a', 40), 'main', 'Release ' || n,
    #|         n = 103, n = 104, 1
    #|  FROM generate_series(1, 104) n
    #|  RETURNING id, tag, commit_sha
    #|)
    #|INSERT INTO release_asset
    #|  (release_id, name, media_type, state, commit_sha, storage_key, location, expires_ms)
    #|SELECT r.id, a.name, 'text/plain', a.state, r.commit_sha, r.tag || '/' || a.name, 'local', 0
    #|FROM releases r
    #|CROSS JOIN (VALUES ('z', 'ready'), ('w', 'pending'), ('x', 'deleted'), ('a', 'ready')) a(name, state)
    #|WHERE r.tag IN ('v2', 'v102', 'v103', 'v104')
    #|ORDER BY a.name DESC, r.id
  ignore(client.execute(sql))
}
