///|
pub type Issue = @store.Issue

///|
pub type IssueSummary = @store.IssueSummary

///|
pub async fn require_issue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  number : @ids.IssueNumber,
) -> Issue {
  let row = @store.find_issue(pool, scope.id, number)
  guard row is Some(row) else {
    raise @domain.NotFound(message="issue not found")
  }
  row
}

///|
pub async fn issue_assignees(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> Array[IssueAssignee] {
  @store.assignees(pool, scope.id).map(row => {
    id: row.id,
    display_name: row.display_name,
    name_key: row.name_key,
  })
}

///|
pub struct IssueAssignee {
  id : Int64
  display_name : String
  name_key : String
}

///|
pub type IssueActivity = @v1.IssueActivity

///|
pub async fn list_issues(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  status : String,
  page : Int64,
  mine : Bool,
  actor_id : @domain.UserId,
  query : String,
) -> Array[Issue] {
  @store.issues(
    pool,
    scope.id,
    status,
    mine,
    actor_id,
    query,
    (page - 1L) * 50L,
  )
}

///|
pub async fn list_issue_summaries(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  status : String,
  page : Int64,
  mine : Bool,
  actor_id : @domain.UserId,
  query : String,
) -> Array[IssueSummary] {
  @store.issue_summaries(
    pool,
    scope.id,
    status,
    mine,
    actor_id,
    query,
    (page - 1L) * 50L,
  )
}

///|
pub async fn list_issue_activity(
  pool : @database.Database,
  issue : Issue,
  page : Int64,
  include_opened~ : Bool = true,
) -> Array[IssueActivity] {
  @store.issue_activity(pool, issue.id, include_opened, (page - 1L) * 50L).map(row => {
    actor: row.actor,
    kind: row.kind,
    body: row.body,
    created_at: row.created_at,
  })
}

///|
pub type IssueNumber = @ids.IssueNumber
