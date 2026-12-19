///|
pub struct Inbox {
  id : Int64
  thread_id : Int64
  owner : String
  repository_name : String
  number : Int64
  title : String
  is_issue : Bool
  kind : String
  actor : String
  version : Int64
  discussion_id : Int64?
  comment_id : Int64?
  is_read : Bool
  created_at : String
}

///|
fn decode_inbox(row : @database.DbRow) -> Inbox raise {
  {
    id: row.get_name("id"),
    thread_id: row.get_name("thread_id"),
    owner: row.get_name("owner"),
    repository_name: row.get_name("repository_name"),
    number: row.get_name("number"),
    title: row.get_name("title"),
    is_issue: row.get_name("is_issue"),
    kind: row.get_name("kind"),
    actor: row.get_name("actor"),
    version: row.get_name("version"),
    discussion_id: row.get_name("discussion_id"),
    comment_id: row.get_name("comment_id"),
    is_read: row.get_name("is_read"),
    created_at: row.get_name("created_at"),
  }
}

///|
pub async fn group_inbox(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  filter : String,
  offset : Int64,
) -> Array[Inbox] {
  client
  .query_all(
    "WITH ranked AS (SELECT *, ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY id DESC) AS position FROM collaboration_notification_visible WHERE user_id = ? AND (? = 'all' OR read_at IS NULL)) SELECT *, issue_id IS NOT NULL AS is_issue, read_at IS NOT NULL AS is_read FROM ranked WHERE position = 1 ORDER BY id DESC LIMIT 51 OFFSET ?",
    params=[actor_id, filter, offset],
  )
  .map(decode_inbox)
}

///|
pub struct ThreadStatus {
  id : Int64
  status : String
  unread : Int64
}

///|
fn decode_threadstatus(row : @database.DbRow) -> ThreadStatus raise {
  {
    id: row.get_name("id"),
    status: row.get_name("status"),
    unread: row.get_name("unread"),
  }
}

///|
pub async fn thread_status(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  values : Array[Int64],
) -> Array[ThreadStatus] {
  let ids = values.map(id => id.to_string()).join(",")
  client
  .query_all(
    "SELECT t.id, COALESCE(i.status, m.status) AS status, (SELECT COUNT(*) FROM collaboration_notification_visible v WHERE v.thread_id = t.id AND v.user_id = ? AND v.read_at IS NULL) AS unread FROM collaboration_thread t LEFT JOIN issue i ON i.id = t.issue_id LEFT JOIN merge_request m ON m.id = t.merge_request_id WHERE t.id IN (\{ids})",
    params=[actor_id],
  )
  .map(decode_threadstatus)
}

///|
pub async fn thread_history(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  values : Array[Int64],
) -> Array[Inbox] {
  let ids = values.map(id => id.to_string()).join(",")
  client
  .query_all(
    "WITH ranked AS (SELECT *, ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY id DESC) AS position FROM collaboration_notification_visible WHERE user_id = ? AND thread_id IN (\{ids})) SELECT *, issue_id IS NOT NULL AS is_issue, read_at IS NOT NULL AS is_read FROM ranked WHERE position <= 10 ORDER BY id DESC",
    params=[actor_id],
  )
  .map(decode_inbox)
}

///|
pub async fn find_notification(
  client : @database.DbClient,
  thread : Int64,
  actor_id : @domain.UserId,
) -> Unit? {
  client
  .query_opt(
    "SELECT id FROM collaboration_notification_visible WHERE thread_id = ? AND user_id = ? LIMIT 1",
    params=[thread, actor_id],
  )
  .map(_ => ())
}

///|
pub async fn read_thread(
  client : @database.DbClient,
  actor_id : @domain.UserId,
  through : Int64,
  thread : Int64,
) -> Int32 {
  client.execute(
    "UPDATE collaboration_notification SET read_at = COALESCE(read_at, datetime('now')) WHERE user_id = ? AND id <= ? AND id IN (SELECT id FROM collaboration_notification_visible WHERE thread_id = ? AND user_id = ?)",
    params=[actor_id, through, thread, actor_id],
  )
}
