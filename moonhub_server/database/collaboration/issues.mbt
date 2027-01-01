///|
pub async fn eligible_assignee(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  id : @domain.UserId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT u.id
    #|FROM "user" AS u
    #|JOIN repository AS r ON r.id = $1
    #|JOIN namespace AS n ON n.id = r.namespace_id
    #|LEFT JOIN organization AS o ON o.id = n.organization_id
    #|WHERE u.id = $2
    #|  AND u.status = 'active'
    #|  AND (
    #|    (n.kind = 'user' AND n.user_id = u.id)
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM organization_member AS om
    #|      WHERE om.organization_id = n.organization_id
    #|        AND om.user_id = u.id
    #|        AND (om.role IN ('owner', 'admin') OR (om.role = 'member' AND o.default_repo_permission = 'write'))
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM team_member AS tm
    #|      JOIN team_repository AS tr
    #|        ON tr.team_id = tm.team_id
    #|       AND tr.organization_id = tm.organization_id
    #|      WHERE tm.organization_id = n.organization_id
    #|        AND tm.user_id = u.id
    #|        AND tr.repository_id = r.id
    #|        AND tr.role IN ('write', 'maintain')
    #|    )
    #|    OR EXISTS (
    #|      SELECT 1
    #|      FROM repository_collaborator AS rc
    #|      WHERE rc.repository_id = r.id
    #|        AND rc.user_id = u.id
    #|        AND rc.role IN ('write', 'maintain')
    #|    )
    #|  )
    #|FOR SHARE OF u, r
  tx.query_opt(sql, params=[repository_id.0, id.0]).map(_ => ())
}

///|
pub async fn issue_access(
  tx : @database.DbTransaction,
  team_id : Int64,
  actor_id : @domain.UserId,
  author_id : @domain.UserId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT u.id
    #|FROM "user" AS u
    #|LEFT JOIN namespace AS n ON n.id = $1
    #|LEFT JOIN organization_member AS m ON m.organization_id = n.organization_id
    #|  AND m.user_id = u.id
    #|WHERE u.id = $2
    #|  AND u.status = 'active'
    #|  AND (u.id = $3 OR u.is_site_admin = TRUE OR (n.kind = 'user' AND n.user_id = u.id) OR m.role IN ('owner', 'admin'))
  tx.query_opt(sql, params=[team_id, actor_id.0, author_id.0]).map(_ => ())
}

///|
pub struct NextIssue {
  number : @ids.IssueNumber
}

///|
fn decode_nextissue(row : @pgclient.Row) -> NextIssue raise {
  { number: @ids.Id::new(row.get_name("number")), }
}

///|
pub async fn next_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
) -> NextIssue {
  let sql =
    // language = SQL
    #|INSERT INTO issue_counter (scope_id, last_number)
    #|VALUES ($1, 1)
    #|ON CONFLICT (scope_id) DO UPDATE SET last_number = issue_counter.last_number + 1
    #|RETURNING last_number AS number
  decode_nextissue(tx.query_one(sql, params=[repository_id.0]))
}

///|
pub struct Identifier {
  id : Int64
}

///|
fn decode_identifier(row : @pgclient.Row) -> Identifier raise {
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
  let sql =
    // language = SQL
    #|INSERT INTO issue (repository_id, number, author_id, title, description, assignee_id)
    #|VALUES ($1, $2, $3, $4, $5, $6)
    #|RETURNING id
  decode_identifier(
    tx.query_one(sql, params=[
      repository_id.0,
      number.0,
      actor_id.0,
      title,
      description,
      assignee.map(id => id.0),
    ]),
  )
}

///|
pub async fn open_issue(
  tx : @database.DbTransaction,
  id : Int64,
  actor_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue_activity (issue_id, actor_id, kind)
    #|VALUES ($1, $2, 'opened')
  tx.execute(sql, params=[id, actor_id.0])
}

///|
pub async fn lock_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  number : @ids.IssueNumber,
) -> Issue? {
  let sql =
    // language = SQL
    $|\{issue_select}
    #|WHERE i.repository_id = $1
    #|  AND i.number = $2
    #|FOR UPDATE OF i
  tx.query_opt(sql, params=[repository_id.0, number.0]).map(Issue::from_row)
}

///|
pub async fn insert_issue_comment(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
  actor_id : @domain.UserId,
  body : String,
) -> Int64 {
  let sql =
    // language = SQL
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES ($1, $2, 'comment', $3)
    #|RETURNING id
  tx.query_one(sql, params=[issue_id.0, actor_id.0, body]).get_name("id")
}

///|
pub async fn touch_issue(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE issue
    #|SET updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $1
  tx.execute(sql, params=[issue_id.0])
}

///|
pub async fn edit_issue(
  tx : @database.DbTransaction,
  title : String,
  description : String,
  assignee : @domain.UserId?,
  issue_id : @ids.IssueId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE issue
    #|SET
    #|  title = $1,
    #|  description = $2,
    #|  assignee_id = $3,
    #|  edit_version = edit_version + 1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $4
  tx.execute(sql, params=[
    title,
    description,
    assignee.map(id => id.0),
    issue_id.0,
  ])
}

///|
pub async fn record_edit(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
  actor_id : @domain.UserId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue_activity (issue_id, actor_id, kind)
    #|VALUES ($1, $2, 'assigned')
  tx.execute(sql, params=[issue_id.0, actor_id.0])
}

///|
pub async fn set_issue_status(
  tx : @database.DbTransaction,
  status : String,
  issue_id : @ids.IssueId,
) -> Int32 {
  let sql =
    // language = SQL
    #|UPDATE issue
    #|SET
    #|  status = $1,
    #|  closed_at = CASE
    #|    WHEN $2 = 'closed' THEN to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|    ELSE NULL
    #|  END,
    #|  edit_version = edit_version + 1,
    #|  updated_at = to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
    #|WHERE id = $3
  tx.execute(sql, params=[status, status, issue_id.0])
}

///|
pub async fn record_issue_activity(
  tx : @database.DbTransaction,
  issue_id : @ids.IssueId,
  actor_id : @domain.UserId,
  action : String,
  body : String,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO issue_activity (issue_id, actor_id, kind, body)
    #|VALUES ($1, $2, $3, $4)
  tx.execute(sql, params=[issue_id.0, actor_id.0, action, body])
}

///|
pub async fn updated_issue(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  number : @ids.IssueNumber,
) -> Issue {
  Issue::from_row(
    tx.query_one(issue_by_number_sql, params=[repository_id.0, number.0]),
  )
}
