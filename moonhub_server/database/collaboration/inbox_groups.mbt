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
fn decode_inbox(row : @pgclient.Row) -> Inbox raise {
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
  client : @database.Database,
  actor_id : @domain.UserId,
  filter : String,
  offset : Int64,
) -> Array[Inbox] {
  let sql =
    // language = SQL
    #|WITH ranked AS (
    #|  SELECT *, ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY id DESC) AS position
    #|  FROM collaboration_notification_visible
    #|  WHERE user_id = $1
    #|    AND ($2 = 'all' OR read_at IS NULL)
    #|)
    #|SELECT *, issue_id IS NOT NULL AS is_issue, read_at IS NOT NULL AS is_read
    #|FROM ranked
    #|WHERE position = 1
    #|ORDER BY id DESC
    #|LIMIT 51
    #|OFFSET $3
  client.query_all(sql, params=[actor_id.0, filter, offset]).map(decode_inbox)
}

///|
pub struct ThreadStatus {
  id : Int64
  status : String
  unread : Int64
}

///|
fn decode_threadstatus(row : @pgclient.Row) -> ThreadStatus raise {
  {
    id: row.get_name("id"),
    status: row.get_name("status"),
    unread: row.get_name("unread"),
  }
}

///|
pub async fn thread_status(
  client : @database.Database,
  actor_id : @domain.UserId,
  values : Array[Int64],
) -> Array[ThreadStatus] {
  let sql =
    // language = SQL
    #|SELECT
    #|  t.id,
    #|  COALESCE(i.status, m.status) AS status,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM collaboration_notification_visible v
    #|    WHERE v.thread_id = t.id
    #|      AND v.user_id = $1
    #|      AND v.read_at IS NULL
    #|  ) AS unread
    #|FROM collaboration_thread t
    #|LEFT JOIN issue i ON i.id = t.issue_id
    #|LEFT JOIN merge_request m ON m.id = t.merge_request_id
    #|WHERE t.id = ANY($2::bigint[])
  client.query_all(sql, params=[actor_id.0, values]).map(decode_threadstatus)
}

///|
pub async fn thread_history(
  client : @database.Database,
  actor_id : @domain.UserId,
  values : Array[Int64],
) -> Array[Inbox] {
  let sql =
    // language = SQL
    #|WITH ranked AS (
    #|  SELECT *, ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY id DESC) AS position
    #|  FROM collaboration_notification_visible
    #|  WHERE user_id = $1
    #|    AND thread_id = ANY($2::bigint[])
    #|)
    #|SELECT *, issue_id IS NOT NULL AS is_issue, read_at IS NOT NULL AS is_read
    #|FROM ranked
    #|WHERE position <= 10
    #|ORDER BY id DESC
  client.query_all(sql, params=[actor_id.0, values]).map(decode_inbox)
}

///|
pub async fn find_notification(
  client : @database.Database,
  thread : Int64,
  actor_id : @domain.UserId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT id
    #|FROM collaboration_notification_visible
    #|WHERE thread_id = $1
    #|  AND user_id = $2
    #|LIMIT 1
  client.query_opt(sql, params=[thread, actor_id.0]).map(_ => ())
}

///|
pub async fn read_thread(
  client : @database.Database,
  actor_id : @domain.UserId,
  through : Int64,
  thread : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE collaboration_notification
    #|SET
    #|  read_at = COALESCE(
    #|    read_at,
    #|    to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|  )
    #|WHERE user_id = $1
    #|  AND id <= $2
    #|  AND id IN (
    #|    SELECT id
    #|    FROM collaboration_notification_visible
    #|    WHERE thread_id = $3
    #|      AND user_id = $4
    #|  )
  client.execute(sql, params=[actor_id.0, through, thread, actor_id.0])
}
