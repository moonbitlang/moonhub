///|
pub async fn inbox(
  client : @database.Database,
  actor_id : @domain.UserId,
  offset : Int64,
  filter : String,
) -> Array[Inbox] {
  let sql = match filter {
    "reviews" =>
      (
        #|SELECT 0::bigint AS id, t.id AS thread_id, owner.name_key AS owner, r.name AS repository_name,
        #|m.number, m.title, FALSE AS is_issue, 'review_requested' AS kind, '' AS actor,
        #|m.current_version AS version, NULL::bigint AS discussion_id, NULL::bigint AS comment_id, TRUE AS is_read, m.updated_at AS created_at
        #|FROM merge_review_request q JOIN merge_request m ON m.id = q.merge_request_id
        #|JOIN collaboration_thread t ON t.merge_request_id = m.id
        #|JOIN collaboration_access a ON a.repository_id = t.repository_id AND a.user_id = q.user_id AND a.contributor
        #|JOIN repository r ON r.id = t.repository_id JOIN team owner ON owner.id = r.team_id
        #|WHERE q.user_id = $1 AND q.pending = TRUE AND m.status = 'open' AND m.draft = FALSE
        #|ORDER BY m.updated_at DESC, m.id DESC LIMIT 51 OFFSET $2
      )
    "assigned" =>
      (
        #|SELECT 0::bigint AS id, t.id AS thread_id, owner.name_key AS owner, r.name AS repository_name,
        #|i.number, i.title, TRUE AS is_issue, 'assigned' AS kind, '' AS actor,
        #|0::bigint AS version, NULL::bigint AS discussion_id, NULL::bigint AS comment_id, TRUE AS is_read, i.updated_at AS created_at
        #|FROM issue i JOIN collaboration_thread t ON t.issue_id = i.id
        #|JOIN collaboration_access a ON a.repository_id = t.repository_id AND a.user_id = i.assignee_id
        #|JOIN repository r ON r.id = t.repository_id JOIN team owner ON owner.id = r.team_id
        #|WHERE i.assignee_id = $1 AND i.status = 'open'
        #|ORDER BY i.updated_at DESC, i.id DESC LIMIT 51 OFFSET $2
      )
    _ =>
      "SELECT *, issue_id IS NOT NULL AS is_issue, read_at IS NOT NULL AS is_read FROM collaboration_notification_visible WHERE user_id = $1\{if filter == "unread" { " AND read_at IS NULL" } else { "" }} ORDER BY id DESC LIMIT 51 OFFSET $2"
  }
  client.query_all(sql, params=[actor_id.0, offset]).map(decode_inbox)
}

///|
pub async fn unread(
  client : @database.Database,
  actor_id : @domain.UserId,
) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM collaboration_notification_visible WHERE user_id = $1 AND read_at IS NULL",
    params=[actor_id.0],
  )
  .get_name("count")
}

///|
pub async fn open_notification(
  tx : @database.DbTransaction,
  id : Int64,
  actor_id : @domain.UserId,
) -> Inbox? {
  tx
  .query_opt(
    "SELECT *, issue_id IS NOT NULL AS is_issue, read_at IS NOT NULL AS is_read FROM collaboration_notification_visible WHERE id = $1 AND user_id = $2",
    params=[id, actor_id.0],
  )
  .map(decode_inbox)
}

///|
pub async fn read_notification(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE collaboration_notification SET read_at = COALESCE(read_at, to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')) WHERE id = $1",
    params=[id],
  )
}

///|
pub async fn mark_read(
  client : @database.Database,
  actor_id : @domain.UserId,
  through : Int64,
) -> Int32 {
  client.execute(
    "UPDATE collaboration_notification SET read_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') WHERE user_id = $1 AND read_at IS NULL AND id <= $2 AND id IN (SELECT id FROM collaboration_notification_visible WHERE user_id = $3)",
    params=[actor_id.0, through, actor_id.0],
  )
}

///|
pub struct Subscription {
  id : Int64
  subscribed : Bool
}

///|
fn decode_subscription(row : @pgclient.Row) -> Subscription raise {
  { id: row.get_name("id"), subscribed: row.get_name("subscribed"), }
}

///|
pub async fn subscription(
  client : @database.Database,
  actor_id : @domain.UserId,
  repository_id : @domain.RepositoryId,
  object_id : Int64,
  issue : Bool,
) -> Subscription? {
  client
  .query_opt(
    "SELECT t.id, COALESCE(s.subscribed, FALSE) AS subscribed FROM collaboration_thread t LEFT JOIN notification_subscription s ON s.thread_id = t.id AND s.user_id = $1 WHERE t.repository_id = $2 AND \{if issue { "t.issue_id" } else { "t.merge_request_id" }} = $3",
    params=[actor_id.0, repository_id.0, object_id],
  )
  .map(decode_subscription)
}

///|
pub struct Thread {
  owner : String
  repository_name : String
  number : Int64
  is_issue : Bool
}

///|
fn decode_thread(row : @pgclient.Row) -> Thread raise {
  {
    owner: row.get_name("owner"),
    repository_name: row.get_name("repository_name"),
    number: row.get_name("number"),
    is_issue: row.get_name("is_issue"),
  }
}

///|
pub async fn thread(
  tx : @database.DbTransaction,
  actor_id : @domain.UserId,
  id : Int64,
) -> Thread? {
  tx
  .query_opt(
    (
      #|SELECT owner.name_key AS owner, r.name AS repository_name,
      #|t.issue_id IS NOT NULL AS is_issue, COALESCE(i.number, m.number) AS number
      #|FROM collaboration_thread t JOIN collaboration_access a ON a.repository_id = t.repository_id AND a.user_id = $1
      #|JOIN repository r ON r.id = t.repository_id JOIN team owner ON owner.id = r.team_id
      #|LEFT JOIN issue i ON i.id = t.issue_id LEFT JOIN merge_request m ON m.id = t.merge_request_id WHERE t.id = $2
    ),
    params=[actor_id.0, id],
  )
  .map(decode_thread)
}

///|
pub async fn subscribe(
  tx : @database.DbTransaction,
  id : Int64,
  actor_id : @domain.UserId,
  subscribed : Bool,
) -> Int32 {
  tx.execute(
    "INSERT INTO notification_subscription(thread_id, user_id, subscribed) VALUES ($1, $2, $3) ON CONFLICT(thread_id, user_id) DO UPDATE SET subscribed = excluded.subscribed",
    params=[id, actor_id.0, subscribed],
  )
}

///|
pub async fn email_enabled(
  client : @database.Database,
  actor_id : @domain.UserId,
) -> Bool {
  client
  .query_one(
    "SELECT COALESCE((SELECT email_enabled FROM notification_preferences WHERE user_id = $1), FALSE) AS enabled",
    params=[actor_id.0],
  )
  .get_name("enabled")
}

///|
pub async fn active_user(
  client : @database.Database,
  actor_id : @domain.UserId,
) -> Unit? {
  client
  .query_opt("SELECT id FROM \"user\" WHERE id = $1 AND status = 'active'", params=[
    actor_id.0,
  ])
  .map(_ => ())
}

///|
pub async fn set_email(
  client : @database.Database,
  actor_id : @domain.UserId,
  enabled : Bool,
) -> Int32 {
  client.execute(
    "INSERT INTO notification_preferences(user_id, email_enabled) VALUES ($1, $2) ON CONFLICT(user_id) DO UPDATE SET email_enabled = excluded.email_enabled",
    params=[actor_id.0, enabled],
  )
}
