///|
let issue_by_number_sql : String =
  // language = SQL
  $|\{issue_select}
  #|WHERE i.repository_id = $1
  #|  AND i.number = $2

///|
pub async fn find_issue(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  number : @ids.IssueNumber,
) -> Issue? {
  client
  .query_opt(issue_by_number_sql, params=[repository_id.0, number.0])
  .map(Issue::from_row)
}

///|
pub struct Person {
  id : Int64
  display_name : String
  name_key : String
}

///|
fn decode_person(row : @pgclient.Row) -> Person raise {
  {
    id: row.get_name("id"),
    display_name: row.get_name("display_name"),
    name_key: row.get_name("name_key"),
  }
}

///|
pub async fn assignees(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
) -> Array[Person] {
  let sql =
    // language = SQL
    #|SELECT u.id, u.display_name, u.name_key
    #|FROM "user" AS u
    #|JOIN repository AS r ON r.id = $1
    #|JOIN namespace AS n ON n.id = r.namespace_id
    #|LEFT JOIN organization AS o ON o.id = n.organization_id
    #|WHERE u.status = 'active'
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
    #|ORDER BY u.name_key
  client.query_all(sql, params=[repository_id.0]).map(decode_person)
}

///|
pub async fn issues(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  status : String,
  mine : Bool,
  actor_id : @domain.UserId,
  query : String,
  offset : Int64,
) -> Array[Issue] {
  let sql =
    // language = SQL
    $|\{issue_select}
    #|WHERE i.repository_id = $1
    #|  AND i.status = $2
    #|  AND (NOT $3 OR i.assignee_id = $4)
    #|  AND ($5 = '' OR strpos(lower(i.title), lower($6)) > 0)
    #|ORDER BY i.number DESC
    #|LIMIT 51
    #|OFFSET $7
  client
  .query_all(sql, params=[
    repository_id.0,
    status,
    mine,
    actor_id.0,
    query,
    query,
    offset,
  ])
  .map(Issue::from_row)
}

///|
pub async fn issue_summaries(
  client : @database.Database,
  repository_id : @domain.RepositoryId,
  status : String,
  mine : Bool,
  actor_id : @domain.UserId,
  query : String,
  offset : Int64,
) -> Array[IssueSummary] {
  let sql =
    // language = SQL
    $|\{issue_summary_select}
    #|WHERE i.repository_id = $1
    #|  AND i.status = $2
    #|  AND (NOT $3 OR i.assignee_id = $4)
    #|  AND ($5 = '' OR strpos(lower(i.title), lower($6)) > 0)
    #|ORDER BY i.number DESC
    #|LIMIT 51
    #|OFFSET $7
  client
  .query_all(sql, params=[
    repository_id.0,
    status,
    mine,
    actor_id.0,
    query,
    query,
    offset,
  ])
  .map(IssueSummary::from_row)
}

///|
pub struct IssueActivity {
  actor : String
  kind : String
  body : String
  created_at : String
}

///|
fn decode_issueactivity(row : @pgclient.Row) -> IssueActivity raise {
  {
    actor: row.get_name("actor"),
    kind: row.get_name("kind"),
    body: row.get_name("body"),
    created_at: row.get_name("created_at"),
  }
}

///|
pub async fn issue_activity(
  client : @database.Database,
  issue_id : @ids.IssueId,
  include_opened : Bool,
  offset : Int64,
) -> Array[IssueActivity] {
  let sql =
    // language = SQL
    #|SELECT a.*, u.display_name AS actor
    #|FROM issue_activity AS a
    #|JOIN "user" AS u ON u.id = a.actor_id
    #|WHERE a.issue_id = $1
    #|  AND ($2 OR a.kind <> 'opened')
    #|ORDER BY a.id DESC
    #|LIMIT 51
    #|OFFSET $3
  client
  .query_all(sql, params=[issue_id.0, include_opened, offset])
  .map(decode_issueactivity)
}

///|
pub struct Issue {
  id : @ids.IssueId
  number : @ids.IssueNumber
  author_id : @domain.UserId
  author : String
  assignee_id : @domain.UserId?
  assignee : String
  title : String
  description : String
  status : String
  edit_version : @ids.IssueEditVersion
  created_at : String
  updated_at : String
}

///|
let issue_select : String =
  // language = SQL
  #|SELECT
  #|  i.*,
  #|  author.display_name AS author,
  #|  COALESCE(assignee.display_name, '') AS assignee
  #|FROM issue AS i
  #|JOIN "user" AS author ON author.id = i.author_id
  #|LEFT JOIN "user" AS assignee ON assignee.id = i.assignee_id

///|
pub struct IssueSummary {
  id : @ids.IssueId
  number : @ids.IssueNumber
  author_id : @domain.UserId
  author : String
  assignee_id : @domain.UserId?
  assignee : String
  title : String
  status : String
  edit_version : @ids.IssueEditVersion
  created_at : String
  updated_at : String
}

///|
let issue_summary_select : String =
  // language = SQL
  #|SELECT
  #|  i.id,
  #|  i.number,
  #|  i.author_id,
  #|  i.assignee_id,
  #|  i.title,
  #|  i.status,
  #|  i.edit_version,
  #|  i.created_at,
  #|  i.updated_at,
  #|  author.display_name AS author,
  #|  COALESCE(assignee.display_name, '') AS assignee
  #|FROM issue AS i
  #|JOIN "user" AS author ON author.id = i.author_id
  #|LEFT JOIN "user" AS assignee ON assignee.id = i.assignee_id

///|
fn IssueSummary::from_row(row : @pgclient.Row) -> IssueSummary raise {
  {
    id: @ids.Id::new(row.get_name("id")),
    number: @ids.Id::new(row.get_name("number")),
    author_id: @ids.Id::new(row.get_name("author_id")),
    author: row.get_name("author"),
    assignee_id: match (row.get_name("assignee_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    assignee: row.get_name("assignee"),
    title: row.get_name("title"),
    status: row.get_name("status"),
    edit_version: @ids.Version::new(row.get_name("edit_version")),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}

///|
fn Issue::from_row(row : @pgclient.Row) -> Issue raise {
  {
    id: @ids.Id::new(row.get_name("id")),
    number: @ids.Id::new(row.get_name("number")),
    author_id: @ids.Id::new(row.get_name("author_id")),
    author: row.get_name("author"),
    assignee_id: match (row.get_name("assignee_id") : Int64?) {
      Some(n) => Some(@ids.Id::new(n))
      None => None
    },
    assignee: row.get_name("assignee"),
    title: row.get_name("title"),
    description: row.get_name("description"),
    status: row.get_name("status"),
    edit_version: @ids.Version::new(row.get_name("edit_version")),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}
