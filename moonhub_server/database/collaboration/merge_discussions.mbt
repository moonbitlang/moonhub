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
fn decode_discussion(row : @pgclient.Row) -> Discussion raise {
  {
    id: row.get_name("id"),
    version: row.get_name("version"),
    resolved: row.get_name("resolved"),
    state_version: @ids.Version::new(row.get_name("state_version")),
    state_actor: row.get_name("state_actor"),
    changed_at: row.get_name("changed_at"),
    author_id: match (row.get_name("author_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    reply_count: row.get_name("reply_count"),
    anchor: (row.get_name("anchor") : String?).map(text => {
      @json.from_json(@json.parse(text))
    }),
  }
}

///|
pub async fn one_discussion(
  client : @database.Database,
  merge_id : Int64,
  id : Int64,
) -> Array[Discussion] {
  let sql =
    // language = SQL
    $|\{discussion_select}
    #|WHERE d.merge_request_id = $1
    #|  AND d.id = $2
  client.query_all(sql, params=[merge_id, id]).map(decode_discussion)
}

///|
pub async fn selected_discussions(
  client : @database.Database,
  merge_id : Int64,
  values : Array[Int64],
) -> Array[Discussion] {
  let sql =
    // language = SQL
    $|\{discussion_select}
    #|WHERE d.merge_request_id = $1
    #|  AND d.id = ANY($2::bigint[])
  client.query_all(sql, params=[merge_id, values]).map(decode_discussion)
}

///|
pub async fn list_discussions(
  client : @database.Database,
  merge_id : Int64,
  filter : String,
  resolved : Bool,
  anchor_version : Int64,
  base : String,
  head : String,
  commit : String,
  offset : Int64,
) -> Array[Discussion] {
  let sql =
    // language = SQL
    $|\{discussion_select}
    #|WHERE d.merge_request_id = $1
    #|  AND ($2 = 'all' OR d.resolved = $3)
    #|  AND (
    #|    CAST($4 AS BIGINT) = 0
    #|    OR (
    #|      d.version = $5
    #|      AND (d.anchor::jsonb ->> 'base_sha') = $6
    #|      AND (d.anchor::jsonb ->> 'head_sha') = $7
    #|      AND (d.anchor::jsonb ->> 'commit_sha') = $8
    #|    )
    #|  )
    #|ORDER BY d.id DESC
    #|LIMIT 51
    #|OFFSET $9
  client
  .query_all(sql, params=[
    merge_id, filter, resolved, anchor_version, anchor_version, base, head, commit,
    offset,
  ])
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
fn decode_activity(row : @pgclient.Row) -> Activity raise {
  {
    id: row.get_name("id"),
    actor_id: match (row.get_name("actor_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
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
  client : @database.Database,
  values : Array[Int64],
) -> Array[Activity] {
  let sql =
    // language = SQL
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM merge_activity a
    #|LEFT JOIN "user" u ON u.id = a.actor_id
    #|WHERE a.id = ANY($1::bigint[])
  client.query_all(sql, params=[values]).map(decode_activity)
}

///|
pub async fn replies(
  client : @database.Database,
  id : Int64,
  offset : Int64,
) -> Array[Activity] {
  let sql =
    // language = SQL
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM merge_activity a
    #|LEFT JOIN "user" u ON u.id = a.actor_id
    #|WHERE a.discussion_id = $1
    #|  AND a.id <> $2
    #|  AND a.kind IN ('comment', 'comment_deleted')
    #|ORDER BY a.id
    #|LIMIT 50
    #|OFFSET $3
  client.query_all(sql, params=[id, id, offset]).map(decode_activity)
}

///|
pub async fn recent_replies(
  client : @database.Database,
  values : Array[Int64],
) -> Array[Activity] {
  let sql =
    // language = SQL
    #|WITH ranked AS (
    #|  SELECT
    #|    a.*,
    #|    ROW_NUMBER() OVER (PARTITION BY a.discussion_id ORDER BY a.id DESC) AS position
    #|  FROM merge_activity a
    #|  WHERE a.discussion_id = ANY($1::bigint[])
    #|    AND a.id <> a.discussion_id
    #|    AND a.kind IN ('comment', 'comment_deleted')
    #|)
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM ranked a
    #|LEFT JOIN "user" u ON u.id = a.actor_id
    #|WHERE a.position <= 3
    #|ORDER BY a.id
  client.query_all(sql, params=[values]).map(decode_activity)
}

///|
pub async fn count_comments(
  client : @database.Database,
  merge_id : Int64,
  whitespace : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM merge_activity
    #|WHERE merge_request_id = $1
    #|  AND (
    #|    kind = 'comment'
    #|    OR (
    #|      kind IN ('approved', 'changes_requested', 'withdrawn')
    #|      AND trim(body, $2) <> ''
    #|    )
    #|  )
  client.query_one(sql, params=[merge_id, whitespace]).get_name("count")
}

///|
pub async fn conversation(
  client : @database.Database,
  merge_id : Int64,
  cursor : Int64,
  target : Int64,
  filter : String,
  resolved : Bool,
) -> Array[Activity] {
  let sql =
    // language = SQL
    #|SELECT a.*, COALESCE(u.display_name, 'Moonhub') AS actor
    #|FROM merge_activity a
    #|LEFT JOIN "user" u ON u.id = a.actor_id
    #|LEFT JOIN merge_discussion d ON d.id = a.id
    #|WHERE a.merge_request_id = $1
    #|  AND a.kind <> 'opened'
    #|  AND (a.discussion_id IS NULL OR a.discussion_id = a.id)
    #|  AND (CAST($2 AS BIGINT) = 0 OR a.id < $3)
    #|  AND (CAST($4 AS BIGINT) = 0 OR a.id <= $5)
    #|  AND ($6 = 'all' OR d.resolved = $7 OR a.id = $8)
    #|ORDER BY a.id DESC
    #|LIMIT 51
  client
  .query_all(sql, params=[
    merge_id, cursor, cursor, target, target, filter, resolved, target,
  ])
  .map(decode_activity)
}

///|
pub async fn count_unresolved(
  client : @database.Database,
  merge_id : Int64,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM merge_discussion
    #|WHERE merge_request_id = $1
    #|  AND resolved = FALSE
  client.query_one(sql, params=[merge_id]).get_name("count")
}

///|
pub struct DiscussionVersion {
  version : Int64
}

///|
fn decode_discussionversion(row : @pgclient.Row) -> DiscussionVersion raise {
  { version: row.get_name("version"), }
}

///|
pub async fn discussion_version(
  tx : @database.DbTransaction,
  id : Int64,
  merge_id : Int64,
) -> DiscussionVersion? {
  let sql =
    // language = SQL
    #|SELECT version
    #|FROM merge_discussion
    #|WHERE id = $1
    #|  AND merge_request_id = $2
  tx.query_opt(sql, params=[id, merge_id]).map(decode_discussionversion)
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
  let sql =
    // language = SQL
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, version, discussion_id)
    #|VALUES ($1, $2, 'comment', $3, $4, $5)
    #|RETURNING id
  tx
  .query_one(sql, params=[merge_id, actor_id.0, body, version, id])
  .get_name("id")
}

///|
pub struct DiscussionState {
  author_id : @domain.UserId?
  resolved : Bool
  state_version : @ids.DiscussionStateVersion
}

///|
fn decode_discussionstate(row : @pgclient.Row) -> DiscussionState raise {
  {
    author_id: match (row.get_name("author_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    resolved: row.get_name("resolved"),
    state_version: @ids.Version::new(row.get_name("state_version")),
  }
}

///|
pub async fn discussion_state(
  tx : @database.DbTransaction,
  id : Int64,
  merge_id : Int64,
) -> DiscussionState? {
  let sql =
    // language = SQL
    #|SELECT author_id, resolved, state_version
    #|FROM merge_discussion
    #|WHERE id = $1
    #|  AND merge_request_id = $2
    #|FOR UPDATE
  tx.query_opt(sql, params=[id, merge_id]).map(decode_discussionstate)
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
  let sql =
    // language = SQL
    #|UPDATE merge_discussion
    #|SET
    #|  resolved = $1,
    #|  state_version = state_version + 1,
    #|  state_actor_id = $2,
    #|  state_changed_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
    #|  AND merge_request_id = $4
    #|  AND state_version = $5
  tx.execute(sql, params=[resolved, actor_id.0, id, merge_id, state_version.0])
}

///|
pub struct Position {
  preceding : Int64
}

///|
fn decode_position(row : @pgclient.Row) -> Position raise {
  { preceding: row.get_name("preceding"), }
}

///|
pub async fn comment_position(
  client : @database.Database,
  discussion : Int64,
  merge_id : Int64,
  comment : Int64,
) -> Position? {
  let sql =
    // language = SQL
    #|SELECT
    #|  c.id,
    #|  (
    #|    SELECT COUNT(*)
    #|    FROM merge_activity a
    #|    WHERE a.discussion_id = c.discussion_id
    #|      AND a.id <> a.discussion_id
    #|      AND a.id < c.id
    #|      AND a.kind IN ('comment', 'comment_deleted')
    #|  ) AS preceding
    #|FROM merge_activity c
    #|JOIN merge_discussion d ON d.id = c.discussion_id
    #|WHERE d.id = $1
    #|  AND d.merge_request_id = $2
    #|  AND c.merge_request_id = d.merge_request_id
    #|  AND c.id = $3
    #|  AND (c.id = d.id OR c.kind IN ('comment', 'comment_deleted'))
  client
  .query_opt(sql, params=[discussion, merge_id, comment])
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
  let sql =
    // language = SQL
    #|INSERT INTO merge_activity (merge_request_id, actor_id, kind, body, version)
    #|VALUES ($1, $2, 'comment', $3, $4)
    #|RETURNING id
  tx.query_one(sql, params=[merge_id, actor_id.0, body, version]).get_name("id")
}

///|
pub async fn anchor(
  tx : @database.DbTransaction,
  anchor : @model.DiffAnchor,
  id : Int64,
  merge_id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_discussion
    #|SET anchor = $1
    #|WHERE id = $2
    #|  AND merge_request_id = $3
  tx.execute(sql, params=[Json(anchor).stringify(), id, merge_id])
}

///|
let discussion_select : String =
  // language = SQL
  #|SELECT
  #|  d.*,
  #|  COALESCE(u.display_name, '') AS state_actor,
  #|  COALESCE(d.state_changed_at, '') AS changed_at,
  #|  (
  #|    SELECT COUNT(*)
  #|    FROM merge_activity a
  #|    WHERE a.discussion_id = d.id
  #|      AND a.id <> d.id
  #|      AND a.kind IN ('comment', 'comment_deleted')
  #|  ) AS reply_count
  #|FROM merge_discussion d
  #|LEFT JOIN "user" u ON u.id = d.state_actor_id
