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
pub(all) struct ReviewTeamCandidate {
  id : Int64
  slug : String
  display_name : String
  eligible_count : Int64
}

///|
pub async fn review_team_candidates(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  author_id : @domain.UserId,
) -> Array[ReviewTeamCandidate] {
  let sql =
    // language = SQL
    #|SELECT
    #|  t.id,
    #|  t.slug,
    #|  t.display_name,
    #|  COUNT(DISTINCT tm.user_id) AS eligible_count
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN team t ON t.organization_id = n.organization_id
    #|JOIN team_repository tr
    #|  ON tr.team_id = t.id
    #| AND tr.organization_id = t.organization_id
    #| AND tr.repository_id = r.id
    #|JOIN team_member tm
    #|  ON tm.team_id = t.id
    #| AND tm.organization_id = t.organization_id
    #|JOIN collaboration_access a
    #|  ON a.user_id = tm.user_id
    #| AND a.repository_id = r.id
    #| AND a.contributor
    #|WHERE r.id = $1
    #|  AND tm.user_id <> $2
    #|GROUP BY t.id, t.slug, t.display_name
    #|HAVING COUNT(DISTINCT tm.user_id) > 0
    #|ORDER BY t.slug
    #|LIMIT 200
  client
  .query_all(sql, params=[repository_id.0, author_id.0])
  .map(row => {
    id: row.get_name("id"),
    slug: row.get_name("slug"),
    display_name: row.get_name("display_name"),
    eligible_count: row.get_name("eligible_count"),
  })
}

///|
fn decode_review(row : @pgclient.Row) -> @v1.Reviewer raise {
  {
    id: @ids.Id::new(row.get_name("user_id")),
    display_name: row.get_name("display_name"),
    request_round: @v1.Version::new(row.get_name("generation")),
    pending: row.get_name("pending"),
    requested_via_team: row.get_name("requested_via_team"),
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
    #|SELECT q.*, u.display_name, t.slug AS requested_via_team
    #|FROM merge_review_request q
    #|JOIN "user" u ON u.id = q.user_id
    #|JOIN collaboration_access a ON a.user_id = u.id
    #|  AND a.repository_id = $1
    #|  AND a.contributor
    #|LEFT JOIN team t ON t.id = q.requested_via_team_id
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
pub async fn repo_organization(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> (Int64, String)? {
  let sql =
    // language = SQL
    #|SELECT o.id, o.name_key
    #|FROM repository r
    #|JOIN namespace n ON n.id = r.namespace_id
    #|JOIN organization o ON o.id = n.organization_id
    #|WHERE r.id = $1
  tx
  .query_opt(sql, params=[repository_id.0])
  .map(row => (row.get_name("id"), row.get_name("name_key")))
}

///|
pub async fn find_org_team_id(
  tx : @database.DbTransaction,
  organization_id : Int64,
  slug : String,
) -> Int64? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM team
    #|WHERE organization_id = $1
    #|  AND slug = $2
  tx
  .query_opt(sql, params=[organization_id, slug])
  .map(row => row.get_name("id"))
}

///|
pub async fn team_has_repo_access(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  repository_id : @domain.RepositoryId,
) -> Bool {
  let sql =
    // language = SQL
    #|SELECT 1
    #|FROM team_repository
    #|WHERE team_id = $1
    #|  AND organization_id = $2
    #|  AND repository_id = $3
  tx.query_opt(sql, params=[team_id, organization_id, repository_id.0])
  is Some(_)
}

///|
pub async fn team_eligible_reviewers(
  tx : @database.DbTransaction,
  team_id : Int64,
  organization_id : Int64,
  repository_id : @domain.RepositoryId,
  author_id : @domain.UserId,
) -> Array[@domain.UserId] {
  let sql =
    // language = SQL
    #|SELECT tm.user_id
    #|FROM team_member tm
    #|JOIN collaboration_access a
    #|  ON a.user_id = tm.user_id
    #| AND a.repository_id = $3
    #| AND a.contributor
    #|WHERE tm.team_id = $1
    #|  AND tm.organization_id = $2
    #|  AND tm.user_id <> $4
    #|ORDER BY tm.user_id
  tx
  .query_all(sql, params=[
    team_id,
    organization_id,
    repository_id.0,
    author_id.0,
  ])
  .map(row => @ids.Id::new(row.get_name("user_id")))
}

///|
pub async fn existing_review_user_ids(
  tx : @database.DbTransaction,
  merge_id : Int64,
) -> Array[@domain.UserId] {
  let sql =
    // language = SQL
    #|SELECT user_id
    #|FROM merge_review_request
    #|WHERE merge_request_id = $1
  tx
  .query_all(sql, params=[merge_id])
  .map(row => @ids.Id::new(row.get_name("user_id")))
}

///|
pub async fn request_review(
  tx : @database.DbTransaction,
  merge_id : Int64,
  reviewer : @domain.UserId,
  actor_id : @domain.UserId,
  via_team_id? : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_review_request (merge_request_id, user_id, requested_by, generation, requested_via_team_id)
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
    #|  ) + CAST(1 AS BIGINT),
    #|  $6
    #|)
    #|ON CONFLICT (merge_request_id, user_id) DO UPDATE
    #|SET
    #|  requested_by = excluded.requested_by,
    #|  generation = merge_review_request.generation + 1,
    #|  pending = TRUE,
    #|  requested_via_team_id = excluded.requested_via_team_id
    #|WHERE merge_review_request.pending = FALSE
  let event_pattern = "review-request:\{merge_id}:\{reviewer.0}:%"
  let webhook_pattern = "review:\{merge_id}:\{reviewer.0}:%"
  tx.execute(sql, params=[
    merge_id,
    reviewer.0,
    actor_id.0,
    event_pattern,
    webhook_pattern,
    via_team_id,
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
