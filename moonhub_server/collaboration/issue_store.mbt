///|
pub type Issue = @store.Issue

///|
pub async fn require_issue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  number : @ids.IssueNumber,
) -> Issue {
  pool.with_client(client => {
    let row = @store.find_issue(client, scope.id, number)
    guard row is Some(row) else {
      raise @domain.NotFound(message="issue not found")
    }
    row
  })
}

///|
pub async fn issue_assignees(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> Array[IssueAssignee] {
  pool.with_client(client => {
    @store.assignees(client, scope.team_id).map(row => {
      id: row.id,
      display_name: row.display_name,
      name_key: row.name_key,
    })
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
  pool.with_client(client => {
    @store.issues(
      client,
      scope.id,
      status,
      mine,
      actor_id,
      query,
      (page - 1L) * 50L,
    )
  })
}

///|
pub async fn list_issue_activity(
  pool : @database.Database,
  issue : Issue,
  page : Int64,
  include_opened~ : Bool = true,
) -> Array[IssueActivity] {
  pool.with_client(client => {
    @store.issue_activity(client, issue.id, include_opened, (page - 1L) * 50L).map(row => {
        actor: row.actor,
        kind: row.kind,
        body: row.body,
        created_at: row.created_at,
      },
    )
  })
}

///|
pub type IssueNumber = @ids.IssueNumber
