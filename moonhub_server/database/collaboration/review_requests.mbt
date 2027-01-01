///|
pub async fn reviewers(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  author_id : @domain.UserId,
) -> Array[Person] {
  let sql =
    // language = SQL
    #|SELECT u.id, u.display_name, u.name_key
    #|FROM "user" u
    #|JOIN collaboration_access a ON a.user_id = u.id
    #|  AND a.repository_id = $1
    #|  AND a.contributor
    #|WHERE u.id <> $2
    #|ORDER BY u.display_name, u.id
    #|LIMIT 1000
  client
  .query_all(sql, params=[repository_id.0, author_id.0])
  .map(decode_person)
}

///|
fn decode_review(row : @pgclient.Row) -> @v1.Reviewer raise {
  {
    id: @ids.Id::new(row.get_name("user_id")),
    display_name: row.get_name("display_name"),
    request_round: @v1.Version::new(row.get_name("generation")),
    pending: row.get_name("pending"),
  }
}

///|
pub async fn requests(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  merge_id : Int64,
) -> Array[@v1.Reviewer] {
  let sql =
    // language = SQL
    #|SELECT q.*, u.display_name
    #|FROM merge_review_request q
    #|JOIN "user" u ON u.id = q.user_id
    #|JOIN collaboration_access a ON a.user_id = u.id
    #|  AND a.repository_id = $1
    #|  AND a.contributor
    #|WHERE q.merge_request_id = $2
    #|ORDER BY u.display_name, u.id
  client.query_all(sql, params=[repository_id.0, merge_id]).map(decode_review)
}

///|
pub async fn ready_for_review(
  tx : @database.DbTransaction,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT m.id
    #|FROM merge_request m
    #|WHERE m.id = $1
    #|  AND m.repository_id = $2
    #|  AND m.status = 'open'
    #|  AND m.draft = FALSE
  tx.query_opt(sql, params=[merge_id, repository_id.0]).map(_ => ())
}

///|
pub async fn can_review(
  tx : @database.DbTransaction,
  reviewer : @domain.UserId,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT user_id
    #|FROM collaboration_access
    #|WHERE user_id = $1
    #|  AND repository_id = $2
    #|  AND contributor
  tx.query_opt(sql, params=[reviewer.0, repository_id.0]).map(_ => ())
}

///|
pub async fn review_count(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reviewer : @domain.UserId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM merge_review_request
    #|WHERE merge_request_id = $1
    #|  AND user_id <> $2
  tx.query_one(sql, params=[merge_id, reviewer.0]).get_name("count")
}

///|
pub async fn request_review(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reviewer : @domain.UserId,
  actor_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_review_request (merge_request_id, user_id, requested_by, generation)
    #|VALUES (
    #|  $1,
    #|  $2,
    #|  $3,
    #|  GREATEST(
    #|    COALESCE((
    #|      SELECT MAX(CAST(split_part(event_key, ':', 4) AS BIGINT))
    #|      FROM collaboration_event
    #|      WHERE event_key LIKE $4
    #|    ), CAST(0 AS BIGINT)),
    #|    COALESCE((
    #|      SELECT MAX(CAST(split_part(event_key, ':', 4) AS BIGINT))
    #|      FROM webhook_event
    #|      WHERE event_key LIKE $5
    #|    ), CAST(0 AS BIGINT))
    #|  ) + CAST(1 AS BIGINT)
    #|)
    #|ON CONFLICT (merge_request_id, user_id) DO UPDATE
    #|SET
    #|  requested_by = excluded.requested_by,
    #|  generation = merge_review_request.generation + 1,
    #|  pending = TRUE
    #|WHERE merge_review_request.pending = FALSE
  let event_pattern = "review-request:\{merge_id}:\{reviewer.0}:%"
  let webhook_pattern = "review:\{merge_id}:\{reviewer.0}:%"
  tx.execute(sql, params=[
    merge_id,
    reviewer.0,
    actor_id.0,
    event_pattern,
    webhook_pattern,
  ])
}

///|
pub async fn open_merge_for_review_management(
  tx : @database.DbTransaction,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT m.id
    #|FROM merge_request m
    #|WHERE m.id = $1
    #|  AND m.repository_id = $2
    #|  AND m.status = 'open'
  tx.query_opt(sql, params=[merge_id, repository_id.0]).map(_ => ())
}

///|
pub async fn complete_review_request(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reviewer : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_review_request
    #|SET pending = FALSE
    #|WHERE merge_request_id = $1
    #|  AND user_id = $2
    #|  AND pending = TRUE
  tx.execute(sql, params=[merge_id, reviewer.0])
}

///|
pub async fn remove_review_request(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reviewer : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_review_request
    #|WHERE merge_request_id = $1
    #|  AND user_id = $2
  tx.execute(sql, params=[merge_id, reviewer.0])
}
