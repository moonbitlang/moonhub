///|
pub async fn find_issue(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  number : @ids.IssueNumber,
) -> Issue? {
  client
  .query_opt("\{issue_select} WHERE i.repository_id = ? AND i.number = ?", params=[
    repository_id, number,
  ])
  .map(Issue::from_row)
}

///|
pub struct Person {
  id : Int64
  display_name : String
  name_key : String
}

///|
fn decode_person(row : @database.DbRow) -> Person raise {
  {
    id: row.get_name("id"),
    display_name: row.get_name("display_name"),
    name_key: row.get_name("name_key"),
  }
}

///|
pub async fn assignees(
  client : @database.DbClient,
  team_id : Int64,
) -> Array[Person] {
  client
  .query_all(
    "SELECT u.id, u.display_name, u.name_key FROM \"user\" AS u JOIN team_member AS tm ON tm.user_id = u.id WHERE tm.team_id = ? AND u.status = 'active' ORDER BY u.name_key",
    params=[team_id],
  )
  .map(decode_person)
}

///|
pub async fn issues(
  client : @database.DbClient,
  repository_id : @domain.RepositoryId,
  status : String,
  mine : Bool,
  actor_id : @domain.UserId,
  query : String,
  offset : Int64,
) -> Array[Issue] {
  client
  .query_all(
    "\{issue_select} WHERE i.repository_id = ? AND i.status = ? AND (CAST(? AS BIGINT) = 0 OR i.assignee_id = ?) AND (? = '' OR instr(lower(i.title), lower(?)) > 0) ORDER BY i.number DESC LIMIT 51 OFFSET ?",
    params=[repository_id, status, mine, actor_id, query, query, offset],
  )
  .map(Issue::from_row)
}

///|
pub struct IssueActivity {
  actor : String
  kind : String
  body : String
  created_at : String
}

///|
fn decode_issueactivity(row : @database.DbRow) -> IssueActivity raise {
  {
    actor: row.get_name("actor"),
    kind: row.get_name("kind"),
    body: row.get_name("body"),
    created_at: row.get_name("created_at"),
  }
}

///|
pub async fn issue_activity(
  client : @database.DbClient,
  issue_id : @ids.IssueId,
  include_opened : Bool,
  offset : Int64,
) -> Array[IssueActivity] {
  client
  .query_all(
    "SELECT a.*, u.display_name AS actor FROM issue_activity AS a JOIN \"user\" AS u ON u.id = a.actor_id WHERE a.issue_id = ? AND (? OR a.kind <> 'opened') ORDER BY a.id DESC LIMIT 51 OFFSET ?",
    params=[issue_id, include_opened, offset],
  )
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
  #|SELECT i.*, author.display_name AS author,
  #|  COALESCE(assignee.display_name, '') AS assignee
  #|FROM issue AS i JOIN "user" AS author ON author.id = i.author_id
  #|LEFT JOIN "user" AS assignee ON assignee.id = i.assignee_id

///|
fn Issue::from_row(row : @database.DbRow) -> Issue raise {
  {
    id: row.get_name("id"),
    number: row.get_name("number"),
    author_id: row.get_name("author_id"),
    author: row.get_name("author"),
    assignee_id: row.get_name("assignee_id"),
    assignee: row.get_name("assignee"),
    title: row.get_name("title"),
    description: row.get_name("description"),
    status: row.get_name("status"),
    edit_version: row.get_name("edit_version"),
    created_at: row.get_name("created_at"),
    updated_at: row.get_name("updated_at"),
  }
}
