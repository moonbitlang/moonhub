///|
pub(all) enum IssueAction {
  Edit(@v1.EditIssue)
  Comment(@v1.IssueComment)
  Close(@v1.ChangeStatus)
  Reopen(@v1.ChangeStatus)
}

///|
fn assignee(change : @v1.Nullable[@v1.ResourceId]?, current : Int64) -> Int64 {
  match change {
    None => current
    Some(Nullable(None)) => 0L
    Some(Nullable(Some(id))) => id.0
  }
}

///|
async fn issue_markdown(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  token : String?,
  text : String,
) -> String {
  // Repository-bound credentials cannot upload inline attachments.
  if token is Some(_) {
    text
  } else {
    @attachments.prepare_markdown(pool, root, scope, actor, text)
  }
}

///|
pub async fn create_issue(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  input : @v1.CreateIssue,
  delegated_token? : String,
) -> @collaboration.Issue {
  let id = @collaboration.create_issue(
    pool,
    scope,
    actor,
    input.title,
    issue_markdown(
      pool,
      root,
      scope,
      actor,
      delegated_token,
      input.description.unwrap_or(""),
    ),
    assignee(input.assignee, 0L),
    delegated_token?,
  )
  @collaboration.require_issue(pool, scope, id)
}

///|
pub async fn change_issue(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  id : Int64,
  action : IssueAction,
  delegated_token? : String,
) -> @collaboration.Issue {
  let issue = @collaboration.require_issue(pool, scope, id)
  let (kind, expected, title, description, assignment, body) = match action {
    Edit(input) =>
      (
        "edit",
        input.edit_version.0,
        input.title,
        input.description,
        input.assignee,
        None,
      )
    Comment(input) =>
      ("comment", issue.edit_version, None, None, None, Some(input.body))
    Close(input) => ("close", input.edit_version.0, None, None, None, None)
    Reopen(input) => ("reopen", input.edit_version.0, None, None, None, None)
  }
  @collaboration.mutate_issue(
    pool,
    scope,
    actor,
    issue,
    expected,
    kind,
    title.unwrap_or(issue.title),
    if description is Some(text) {
      issue_markdown(pool, root, scope, actor, delegated_token, text)
    } else {
      issue.description
    },
    assignee(assignment, issue.assignee_id),
    if body is Some(text) {
      issue_markdown(pool, root, scope, actor, delegated_token, text)
    } else {
      ""
    },
    delegated_token?,
  )
  @collaboration.require_issue(pool, scope, id)
}
