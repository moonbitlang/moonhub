///|
pub async fn reviewers(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  author_id : @domain.UserId,
) -> Array[Person] {
  client
  .query_all(
    "SELECT u.id, u.display_name, u.name_key FROM \"user\" u JOIN collaboration_access a ON a.user_id = u.id AND a.repository_id = ? AND a.contributor = 1 WHERE u.id <> ? ORDER BY u.display_name, u.id LIMIT 1000",
    params=[repository_id, author_id],
  )
  .map(decode_person)
}

///|
fn decode_review(row : @database.DbRow) -> @v1.Reviewer raise {
  {
    id: row.get_name("user_id"),
    display_name: row.get_name("display_name"),
    version: @v1.RevisionVersion::new(row.get_name("version")),
    pending: row.get_name("pending"),
  }
}

///|
pub async fn requests(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  merge_id : Int64,
) -> Array[@v1.Reviewer] {
  client
  .query_all(
    "SELECT q.*, u.display_name FROM merge_review_request q JOIN \"user\" u ON u.id = q.user_id JOIN collaboration_access a ON a.user_id = u.id AND a.repository_id = ? AND a.contributor = 1 WHERE q.merge_request_id = ? ORDER BY u.display_name, u.id",
    params=[repository_id, merge_id],
  )
  .map(decode_review)
}

///|
pub async fn check_review_version(
  tx : @database.DbTransaction,
  merge_id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Unit? {
  tx
  .query_opt(
    "SELECT m.id FROM merge_request m WHERE m.id = ? AND m.repository_id = ? AND m.current_version = ? AND m.status = 'open' AND m.draft = 0",
    params=[merge_id, repository_id, version],
  )
  .map(_ => ())
}

///|
pub async fn can_review(
  tx : @database.DbTransaction,
  reviewer : @domain.UserId,
  repository_id : @domain.RepositoryId,
) -> Unit? {
  tx
  .query_opt(
    "SELECT user_id FROM collaboration_access WHERE user_id = ? AND repository_id = ? AND contributor = 1",
    params=[reviewer, repository_id],
  )
  .map(_ => ())
}

///|
pub async fn review_count(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reviewer : @domain.UserId,
) -> Int64 {
  tx
  .query_one(
    "SELECT COUNT(*) AS count FROM merge_review_request WHERE merge_request_id = ? AND user_id <> ?",
    params=[merge_id, reviewer],
  )
  .get_name("count")
}

///|
pub async fn request_review(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reviewer : @domain.UserId,
  actor_id : @domain.UserId,
  version : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO merge_review_request(merge_request_id, user_id, requested_by, version) VALUES (?, ?, ?, ?) ON CONFLICT(merge_request_id, user_id) DO UPDATE SET requested_by = excluded.requested_by, version = excluded.version, generation = merge_review_request.generation + 1, pending = 1 WHERE merge_review_request.pending = 0 OR merge_review_request.version <> excluded.version",
    params=[merge_id, reviewer, actor_id, version],
  )
}
