///|
pub struct Discussion {
  id : Int64
  version : Int64
  resolved : Bool
  state_version : @ids.DiscussionStateVersion
  state_actor : String
  changed_at : String
  author_id : @domain.UserId?
  reply_count : Int64
  anchor : @model.DiffAnchor?
}

///|
fn decode_discussion(row : @database.DbRow) -> Discussion raise {
  {
    id: row.get_name("id"),
    version: row.get_name("version"),
    resolved: row.get_name("resolved"),
    state_version: row.get_name("state_version"),
    state_actor: row.get_name("state_actor"),
    changed_at: row.get_name("changed_at"),
    author_id: row.get_name("author_id"),
    reply_count: row.get_name("reply_count"),
    anchor: (row.get_name("anchor") : String?).map(text => {
      @json.from_json(@json.parse(text))
    }),
  }
}

///|
pub async fn one_discussion(
  client : @database.DbClient,
  merge_id : Int64,
  id : Int64,
) -> Array[Discussion] {
  client
  .query_all("\{discussion_select} WHERE d.merge_request_id = ? AND d.id = ?", params=[
    merge_id, id,
  ])
  .map(decode_discussion)
}

///|
pub async fn selected_discussions(
  client : @database.DbClient,
  merge_id : Int64,
  values : Array[Int64],
) -> Array[Discussion] {
  let list = values.map(id => id.to_string()).join(",")
  client
  .query_all(
    "\{discussion_select} WHERE d.merge_request_id = ? AND d.id IN (\{list})",
    params=[merge_id],
  )
  .map(decode_discussion)
}

///|
pub async fn list_discussions(
  client : @database.DbClient,
  merge_id : Int64,
  filter : String,
  resolved : Bool,
  anchor_version : Int64,
  base : String,
  head : String,
  commit : String,
  offset : Int64,
) -> Array[Discussion] {
  client
  .query_all(
    "\{discussion_select} WHERE d.merge_request_id = ? AND (? = 'all' OR d.resolved = ?) AND (CAST(? AS BIGINT) = 0 OR (d.version = ? AND json_extract(d.anchor, '$.base_sha') = ? AND json_extract(d.anchor, '$.head_sha') = ? AND json_extract(d.anchor, '$.commit_sha') = ?)) ORDER BY d.id DESC LIMIT 51 OFFSET ?",
    params=[
      merge_id, filter, resolved, anchor_version, anchor_version, base, head, commit,
      offset,
    ],
  )
  .map(decode_discussion)
}

///|
pub struct Activity {
  id : Int64
  actor_id : @domain.UserId?
  actor : String
  kind : String
  body : String
  created_at : String
  version : Int64
  discussion_id : Int64?
}

///|
fn decode_activity(row : @database.DbRow) -> Activity raise {
  {
    id: row.get_name("id"),
    actor_id: row.get_name("actor_id"),
    actor: row.get_name("actor"),
    kind: row.get_name("kind"),
    body: row.get_name("body"),
    created_at: row.get_name("created_at"),
    version: row.get_name("version"),
    discussion_id: row.get_name("discussion_id"),
  }
}

///|
pub async fn roots(
  client : @database.DbClient,
  values : Array[Int64],
) -> Array[Activity] {
  let ids = values.map(id => id.to_string()).join(",")
  client
  .query_all(
    "SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor FROM merge_activity a LEFT JOIN \"user\" u ON u.id = a.actor_id WHERE a.id IN (\{ids})",
  )
  .map(decode_activity)
}

///|
pub async fn replies(
  client : @database.DbClient,
  id : Int64,
  offset : Int64,
) -> Array[Activity] {
  client
  .query_all(
    "SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor FROM merge_activity a LEFT JOIN \"user\" u ON u.id = a.actor_id WHERE a.discussion_id = ? AND a.id <> ? AND a.kind IN ('comment', 'comment_deleted') ORDER BY a.id LIMIT 50 OFFSET ?",
    params=[id, id, offset],
  )
  .map(decode_activity)
}

///|
pub async fn recent_replies(
  client : @database.DbClient,
  values : Array[Int64],
) -> Array[Activity] {
  let ids = values.map(id => id.to_string()).join(",")
  client
  .query_all(
    "WITH ranked AS (SELECT a.*, ROW_NUMBER() OVER (PARTITION BY a.discussion_id ORDER BY a.id DESC) AS position FROM merge_activity a WHERE a.discussion_id IN (\{ids}) AND a.id <> a.discussion_id AND a.kind IN ('comment', 'comment_deleted')) SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor FROM ranked a LEFT JOIN \"user\" u ON u.id = a.actor_id WHERE a.position <= 3 ORDER BY a.id",
  )
  .map(decode_activity)
}

///|
pub async fn count_comments(
  client : @database.DbClient,
  merge_id : Int64,
  whitespace : String,
) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM merge_activity WHERE merge_request_id = ? AND (kind = 'comment' OR (kind IN ('approved', 'changes_requested', 'withdrawn') AND trim(body, ?) <> ''))",
    params=[merge_id, whitespace],
  )
  .get_name("count")
}

///|
pub async fn conversation(
  client : @database.DbClient,
  merge_id : Int64,
  cursor : Int64,
  target : Int64,
  filter : String,
  resolved : Bool,
) -> Array[Activity] {
  let sql =
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM merge_activity a LEFT JOIN "user" u ON u.id = a.actor_id
    #|LEFT JOIN merge_discussion d ON d.id = a.id
    #|WHERE a.merge_request_id = ? AND a.kind <> 'opened'
    #|AND (a.discussion_id IS NULL OR a.discussion_id = a.id)
    #|AND (CAST(? AS BIGINT) = 0 OR a.id < ?)
    #|AND (CAST(? AS BIGINT) = 0 OR a.id <= ?)
    #|AND (? = 'all' OR d.resolved = ? OR a.id = ?)
    #|ORDER BY a.id DESC LIMIT 51
  client
  .query_all(sql, params=[
    merge_id, cursor, cursor, target, target, filter, resolved, target,
  ])
  .map(decode_activity)
}

///|
pub async fn count_unresolved(
  client : @database.DbClient,
  merge_id : Int64,
) -> Int64 {
  client
  .query_one(
    "SELECT COUNT(*) AS count FROM merge_discussion WHERE merge_request_id = ? AND resolved = 0",
    params=[merge_id],
  )
  .get_name("count")
}

///|
pub struct DiscussionVersion {
  version : Int64
}

///|
fn decode_discussionversion(row : @database.DbRow) -> DiscussionVersion raise {
  { version: row.get_name("version"), }
}

///|
pub async fn discussion_version(
  tx : @database.DbTransaction,
  id : Int64,
  merge_id : Int64,
) -> DiscussionVersion? {
  tx
  .query_opt(
    "SELECT version FROM merge_discussion WHERE id = ? AND merge_request_id = ?",
    params=[id, merge_id],
  )
  .map(decode_discussionversion)
}

///|
pub async fn insert_reply(
  tx : @database.DbTransaction,
  merge_id : Int64,
  actor_id : @domain.UserId,
  body : String,
  version : Int64,
  id : Int64,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO merge_activity(merge_request_id, actor_id, kind, body, version, discussion_id) VALUES (?, ?, 'comment', ?, ?, ?) RETURNING id",
    params=[merge_id, actor_id, body, version, id],
  )
  .get_name("id")
}

///|
pub struct DiscussionState {
  author_id : @domain.UserId?
  resolved : Bool
  state_version : @ids.DiscussionStateVersion
}

///|
fn decode_discussionstate(row : @database.DbRow) -> DiscussionState raise {
  {
    author_id: row.get_name("author_id"),
    resolved: row.get_name("resolved"),
    state_version: row.get_name("state_version"),
  }
}

///|
pub async fn discussion_state(
  tx : @database.DbTransaction,
  id : Int64,
  merge_id : Int64,
) -> DiscussionState? {
  tx
  .query_opt(
    "SELECT author_id, resolved, state_version FROM merge_discussion WHERE id = ? AND merge_request_id = ? FOR UPDATE",
    params=[id, merge_id],
  )
  .map(decode_discussionstate)
}

///|
pub async fn resolve(
  tx : @database.DbTransaction,
  resolved : Bool,
  actor_id : @domain.UserId,
  id : Int64,
  merge_id : Int64,
  state_version : @ids.DiscussionStateVersion,
) -> Int32 {
  tx.execute(
    "UPDATE merge_discussion SET resolved = ?, state_version = state_version + 1, state_actor_id = ?, state_changed_at = datetime('now') WHERE id = ? AND merge_request_id = ? AND state_version = ?",
    params=[resolved, actor_id, id, merge_id, state_version],
  )
}

///|
pub struct Position {
  preceding : Int64
}

///|
fn decode_position(row : @database.DbRow) -> Position raise {
  { preceding: row.get_name("preceding"), }
}

///|
pub async fn comment_position(
  client : @database.DbClient,
  discussion : Int64,
  merge_id : Int64,
  comment : Int64,
) -> Position? {
  client
  .query_opt(
    "SELECT c.id, (SELECT COUNT(*) FROM merge_activity a WHERE a.discussion_id = c.discussion_id AND a.id <> a.discussion_id AND a.id < c.id AND a.kind IN ('comment', 'comment_deleted')) AS preceding FROM merge_activity c JOIN merge_discussion d ON d.id = c.discussion_id WHERE d.id = ? AND d.merge_request_id = ? AND c.merge_request_id = d.merge_request_id AND c.id = ? AND (c.id = d.id OR c.kind IN ('comment', 'comment_deleted'))",
    params=[discussion, merge_id, comment],
  )
  .map(decode_position)
}

///|
pub async fn insert_root(
  tx : @database.DbTransaction,
  merge_id : Int64,
  actor_id : @domain.UserId,
  body : String,
  version : Int64,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO merge_activity(merge_request_id, actor_id, kind, body, version) VALUES (?, ?, 'comment', ?, ?) RETURNING id",
    params=[merge_id, actor_id, body, version],
  )
  .get_name("id")
}

///|
pub async fn anchor(
  tx : @database.DbTransaction,
  anchor : @model.DiffAnchor,
  id : Int64,
  merge_id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE merge_discussion SET anchor = ? WHERE id = ? AND merge_request_id = ?",
    params=[Json(anchor).stringify(), id, merge_id],
  )
}

///|
let discussion_select : String =
  #|SELECT d.*, COALESCE(u.display_name, '') AS state_actor,
  #|COALESCE(d.state_changed_at, '') AS changed_at,
  #|(SELECT COUNT(*) FROM merge_activity a WHERE a.discussion_id = d.id AND a.id <> d.id AND a.kind IN ('comment', 'comment_deleted')) AS reply_count
  #|FROM merge_discussion d LEFT JOIN "user" u ON u.id = d.state_actor_id
