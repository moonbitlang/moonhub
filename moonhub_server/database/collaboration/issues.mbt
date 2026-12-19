///|
pub async fn eligible_assignee(
  tx : @database.DbTransaction,
  team_id : Int64,
  id : @domain.UserId,
) -> Unit? {
  tx
  .query_opt(
    "SELECT u.id FROM \"user\" AS u JOIN team_member AS tm ON tm.user_id = u.id WHERE tm.team_id = ? AND u.id = ? AND u.status = 'active'",
    params=[team_id, id],
  )
  .map(_ => ())
}

///|
pub async fn issue_access(
  tx : @database.DbTransaction,
  team_id : Int64,
  actor_id : @domain.UserId,
  author_id : @domain.UserId,
) -> Unit? {
  tx
  .query_opt(
    (
      #|SELECT u.id
      #|FROM "user" AS u
      #|LEFT JOIN team_member AS m ON m.team_id = ? AND m.user_id = u.id
      #|WHERE u.id = ? AND u.status = 'active'
      #|  AND (u.id = ? OR u.is_site_admin = 1 OR m.role IN ('owner', 'admin'))
    ),
    params=[team_id, actor_id, author_id],
  )
  .map(_ => ())
}

///|
pub struct NextIssue {
  number : @ids.IssueNumber
}

///|
fn decode_nextissue(row : @database.DbRow) -> NextIssue raise {
  { number: row.get_name("number"), }
}

///|
pub async fn next_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> NextIssue {
  decode_nextissue(
    tx.query_one(
      "SELECT COALESCE(MAX(number), 0) + 1 AS number FROM issue WHERE repository_id = ?",
      params=[repository_id],
    ),
  )
}

///|
pub struct Identifier {
  id : Int64
}

///|
fn decode_identifier(row : @database.DbRow) -> Identifier raise {
  { id: row.get_name("id"), }
}

///|
pub async fn insert_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  number : @ids.IssueNumber,
  actor_id : @domain.UserId,
  title : String,
  description : String,
  assignee : @domain.UserId?,
) -> Identifier {
  decode_identifier(
    tx.query_one(
      "INSERT INTO issue (repository_id, number, author_id, title, description, assignee_id) VALUES (?, ?, ?, ?, ?, ?) RETURNING id",
      params=[repository_id, number, actor_id, title, description, assignee],
    ),
  )
}

///|
pub async fn open_issue(
  tx : @database.DbTransaction,
  id : Int64,
  actor_id : @domain.UserId,
) -> Int32 {
  tx.execute(
    "INSERT INTO issue_activity (issue_id, actor_id, kind) VALUES (?, ?, 'opened')",
    params=[id, actor_id],
  )
}

///|
pub async fn lock_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  number : @ids.IssueNumber,
) -> Issue? {
  tx
  .query_opt(
    "\{issue_select} WHERE i.repository_id = ? AND i.number = ?" +
    " FOR UPDATE OF i",
    params=[repository_id, number],
  )
  .map(Issue::from_row)
}

///|
pub async fn insert_issue_comment(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
  actor_id : @domain.UserId,
  body : String,
) -> Int64 {
  tx
  .query_one(
    "INSERT INTO issue_activity (issue_id, actor_id, kind, body) VALUES (?, ?, 'comment', ?) RETURNING id",
    params=[issue_id, actor_id, body],
  )
  .get_name("id")
}

///|
pub async fn touch_issue(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
) -> Int32 {
  tx.execute("UPDATE issue SET updated_at = datetime('now') WHERE id = ?", params=[
    issue_id,
  ])
}

///|
pub async fn edit_issue(
  tx : @database.DbTransaction,
  title : String,
  description : String,
  assignee : @domain.UserId?,
  issue_id : @ids.IssueId,
) -> Int32 {
  tx.execute(
    "UPDATE issue SET title = ?, description = ?, assignee_id = ?, edit_version = edit_version + 1, updated_at = datetime('now') WHERE id = ?",
    params=[title, description, assignee, issue_id],
  )
}

///|
pub async fn record_edit(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
  actor_id : @domain.UserId,
) -> Int32 {
  tx.execute(
    "INSERT INTO issue_activity (issue_id, actor_id, kind) VALUES (?, ?, 'assigned')",
    params=[issue_id, actor_id],
  )
}

///|
pub async fn set_issue_status(
  tx : @database.DbTransaction,
  status : String,
  issue_id : @ids.IssueId,
) -> Int32 {
  tx.execute(
    "UPDATE issue SET status = ?, closed_at = CASE WHEN ? = 'closed' THEN datetime('now') ELSE NULL END, edit_version = edit_version + 1, updated_at = datetime('now') WHERE id = ?",
    params=[status, status, issue_id],
  )
}

///|
pub async fn record_issue_activity(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
  actor_id : @domain.UserId,
  action : String,
  body : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO issue_activity (issue_id, actor_id, kind, body) VALUES (?, ?, ?, ?)",
    params=[issue_id, actor_id, action, body],
  )
}

///|
pub async fn updated_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  number : @ids.IssueNumber,
) -> Issue {
  Issue::from_row(
    tx.query_one("\{issue_select} WHERE i.repository_id = ? AND i.number = ?", params=[
      repository_id, number,
    ]),
  )
}
