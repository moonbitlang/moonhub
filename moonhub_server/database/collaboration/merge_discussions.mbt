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
  remapping : Bool
  display_anchor : @model.DiffAnchor?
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
    remapping: row.get_name("remapping"),
    display_anchor: (row.get_name("display_anchor") : String?).map(text => {
      @json.from_json(@json.parse(text))
    }),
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
    #|    OR EXISTS (SELECT FROM merge_discussion_position p WHERE p.id=d.id
    #|      AND (p.anchor::jsonb ->> 'base_sha') = $5
    #|      AND (p.anchor::jsonb ->> 'head_sha') = $6
    #|      AND (p.anchor::jsonb ->> 'commit_sha') = $7)
    #|  )
    #|ORDER BY d.id DESC
    #|LIMIT 51
    #|OFFSET $8
  client
  .query_all(sql, params=[
    merge_id, filter, resolved, anchor_version, base, head, commit, offset,
  ])
  .map(decode_discussion)
}

///|
pub struct Activity {
  before_sha : String?
  after_sha : String?
  push_deploy_key_id : Int64?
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
    before_sha: row.get_name("before_sha"),
    after_sha: row.get_name("after_sha"),
    push_deploy_key_id: row.get_name("push_deploy_key_id"),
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
  #|  EXISTS (SELECT FROM merge_discussion_remap j WHERE j.merge_request_id=d.merge_request_id
  #|    AND d.anchor::jsonb->>'commit_sha' = ''
  #|    AND (d.anchor::jsonb->>'base_sha' <> j.base_sha OR d.anchor::jsonb->>'head_sha' <> j.head_sha)
  #|    AND d.display_anchor IS NULL) AS remapping,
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

///|
pub async fn original_anchors(
  client : @database.Database,
  merge_id : Int64,
) -> Array[(Int64, @model.DiffAnchor)] {
  let sql =
    // language = SQL
    #|SELECT id, anchor FROM merge_discussion WHERE merge_request_id = $1
    #| AND anchor IS NOT NULL AND anchor::jsonb->>'commit_sha' = ''
    #|ORDER BY id DESC LIMIT 100
  client
  .query_all(sql, params=[merge_id])
  .map(row => {
    let text : String = row.get_name("anchor")
    (row.get_name("id"), @json.from_json(@json.parse(text)))
  })
}

///|
pub async fn schedule_historical_anchor(
  tx : @database.DbTransaction,
  id : Int64,
) -> Unit {
  let sql =
    // language = SQL
    #|INSERT INTO merge_discussion_remap(merge_request_id,base_sha,head_sha)
    #|SELECT id,merge_base_sha,head_sha FROM merge_request WHERE id=$1 AND head_sha IS NOT NULL
    #|ON CONFLICT (merge_request_id) DO UPDATE
    #|SET token=DEFAULT, failures=0, due_at=DEFAULT, lease_until=NULL,
    #|    base_sha=excluded.base_sha, head_sha=excluded.head_sha
  ignore(tx.execute(sql, params=[id]))
}

///|
pub struct Remap {
  id : Int64
  repository_id : @domain.RepositoryId
  team_id : Int64
  owner : String
  name : String
  base : String
  head : String
  token : Int64
  failures : Int32
}

///|
pub async fn claim_remap(client : @database.Database) -> Remap? {
  let sql =
    // language = SQL
    #|WITH next AS (
    #|  SELECT j.merge_request_id, r.id AS repository_id, r.namespace_id AS team_id, ns.name_key, r.name
    #|  FROM merge_discussion_remap j JOIN merge_request m ON m.id=j.merge_request_id
    #|  JOIN repository r ON r.id=m.repository_id JOIN namespace ns ON ns.id=r.namespace_id
    #|  WHERE r.ready AND j.due_at<=statement_timestamp()
    #|    AND (j.lease_until IS NULL OR j.lease_until<=statement_timestamp())
    #|    AND m.comparison_state='current' AND m.comparison_processed=m.comparison_requested
    #|  ORDER BY j.due_at,j.merge_request_id LIMIT 1 FOR UPDATE OF j SKIP LOCKED
    #|)
    #|UPDATE merge_discussion_remap j SET token=DEFAULT, lease_until=clock_timestamp()+interval '30 seconds'
    #|FROM next n WHERE j.merge_request_id=n.merge_request_id
    #|RETURNING j.*,n.repository_id,n.team_id,n.name_key,n.name
  client
  .query_opt(sql)
  .map(row => Remap::{
    id: row.get_name("merge_request_id"),
    repository_id: @ids.Id::new(row.get_name("repository_id")),
    team_id: row.get_name("team_id"),
    owner: row.get_name("name_key"),
    name: row.get_name("name"),
    base: row.get_name("base_sha"),
    head: row.get_name("head_sha"),
    token: row.get_name("token"),
    failures: row.get_name("failures"),
  })
}

///|
pub async fn defer_remap(
  client : @database.Database,
  job : Remap,
  failed~ : Bool,
) -> Unit {
  let retry =
    // language = SQL
    #|UPDATE merge_discussion_remap SET lease_until=NULL, token=DEFAULT,
    #| failures=failures + $3, due_at=clock_timestamp()+interval '1 second'
    #|WHERE merge_request_id=$1 AND token=$2
  let abandon =
    // language = SQL
    #|DELETE FROM merge_discussion_remap WHERE merge_request_id=$1 AND token=$2
  if failed && job.failures >= 3 {
    ignore(client.execute(abandon, params=[job.id, job.token]))
  } else {
    ignore(
      client.execute(retry, params=[
        job.id,
        job.token,
        if failed {
          1
        } else {
          0
        },
      ]),
    )
  }
}

///|
// Lock the PR before consuming its lease. A rollback restores both the job
// and every display position. A lease reclaimed in the meantime wins.
pub async fn publish_remap(
  tx : @database.DbTransaction,
  job : Remap,
  positions : Array[(Int64, @model.DiffAnchor)],
) -> Bool {
  let lock =
    // language = SQL
    #|SELECT id FROM merge_request WHERE id=$1 AND repository_id=$2 AND merge_base_sha=$3 AND head_sha=$4
    #|  AND comparison_state='current' AND comparison_processed=comparison_requested FOR UPDATE SKIP LOCKED
  let consume =
    // language = SQL
    #|DELETE FROM merge_discussion_remap WHERE merge_request_id=$1 AND token=$2
    #|  AND base_sha=$3 AND head_sha=$4 AND lease_until>clock_timestamp()
  let update =
    // language = SQL
    #|UPDATE merge_discussion d SET display_anchor=p.anchor
    #|FROM unnest($2::bigint[], $3::text[]) AS p(id,anchor)
    #|WHERE d.merge_request_id=$1 AND d.id=p.id AND d.display_anchor IS DISTINCT FROM p.anchor
  guard tx.query_opt(lock, params=[
      job.id,
      job.repository_id.0,
      job.base,
      job.head,
    ])
    is Some(_) &&
    tx.execute(consume, params=[job.id, job.token, job.base, job.head]) == 1 else {
    return false
  }
  if !positions.is_empty() {
    ignore(
      tx.execute(update, params=[
        job.id,
        positions.map(p => p.0),
        positions.map(p => Json(p.1).stringify()),
      ]),
    )
  }
  true
}

///|
pub struct PendingComment {
  id : Int64
  merge_request_id : Int64
  author_id : @domain.UserId
  version : Int64
  anchor : @model.DiffAnchor
  body : String
  created_at : String
  updated_at : String
}

///|
fn decode_pending_comment(row : @pgclient.Row) -> PendingComment raise {
  let anchor_text : String = row.get_name("anchor")
  {
    id: row.get_name("id"),
    merge_request_id: row.get_name("merge_request_id"),
    author_id: @ids.Id::new(row.get_name("author_id")),
    version: row.get_name("version"),
    anchor: @json.from_json(@json.parse(anchor_text)),
    body: row.get_name("body"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}

///|
pub async fn list_pending_comments(
  client : @database.Database,
  merge_id : Int64,
  author_id : @domain.UserId,
) -> Array[PendingComment] {
  let sql =
    // language = SQL
    #|SELECT id, merge_request_id, author_id, version, anchor, body, created_at, updated_at
    #|FROM merge_pending_comment
    #|WHERE merge_request_id = $1
    #|  AND author_id = $2
    #|ORDER BY id ASC
  client
  .query_all(sql, params=[merge_id, author_id.0])
  .map(decode_pending_comment)
}

///|
pub async fn count_pending_comments_tx(
  tx : @database.DbTransaction,
  merge_id : Int64,
  author_id : @domain.UserId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT COUNT(*) AS count
    #|FROM merge_pending_comment
    #|WHERE merge_request_id = $1
    #|  AND author_id = $2
  tx.query_one(sql, params=[merge_id, author_id.0]).get_name("count")
}

///|
pub async fn insert_pending_comment(
  tx : @database.DbTransaction,
  merge_id : Int64,
  author_id : @domain.UserId,
  version : Int64,
  anchor : @model.DiffAnchor,
  body : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO merge_pending_comment (merge_request_id, author_id, version, anchor, body)
    #|VALUES ($1, $2, $3, $4, $5)
    #|RETURNING id
  tx
  .query_one(sql, params=[
    merge_id,
    author_id.0,
    version,
    Json(anchor).stringify(),
    body,
  ])
  .get_name("id")
}

///|
pub async fn update_pending_comment(
  tx : @database.DbTransaction,
  merge_id : Int64,
  author_id : @domain.UserId,
  id : Int64,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE merge_pending_comment
    #|SET body = $4,
    #|    updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE merge_request_id = $1
    #|  AND author_id = $2
    #|  AND id = $3
  tx.execute(sql, params=[merge_id, author_id.0, id, body])
}

///|
pub async fn delete_pending_comment(
  tx : @database.DbTransaction,
  merge_id : Int64,
  author_id : @domain.UserId,
  id : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_pending_comment
    #|WHERE merge_request_id = $1
    #|  AND author_id = $2
    #|  AND id = $3
  tx.execute(sql, params=[merge_id, author_id.0, id])
}

///|
pub async fn delete_all_pending_comments(
  tx : @database.DbTransaction,
  merge_id : Int64,
  author_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|DELETE FROM merge_pending_comment
    #|WHERE merge_request_id = $1
    #|  AND author_id = $2
  tx.execute(sql, params=[merge_id, author_id.0])
}

///|
pub async fn take_pending_comments(
  tx : @database.DbTransaction,
  merge_id : Int64,
  author_id : @domain.UserId,
) -> Array[PendingComment] {
  let select_sql =
    // language = SQL
    #|SELECT id, merge_request_id, author_id, version, anchor, body, created_at, updated_at
    #|FROM merge_pending_comment
    #|WHERE merge_request_id = $1
    #|  AND author_id = $2
    #|ORDER BY id ASC
    #|FOR UPDATE
  let rows = tx
    .query_all(select_sql, params=[merge_id, author_id.0])
    .map(decode_pending_comment)
  if !rows.is_empty() {
    ignore(delete_all_pending_comments(tx, merge_id, author_id))
  }
  rows
}
