///|
pub(all) enum IssueAction {
  Edit(@v1.EditIssue)
  Comment(@v1.IssueComment)
  Close(@v1.ChangeStatus)
  Reopen(@v1.ChangeStatus)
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
    @v1.patch(input.assignee, id => id.0).apply(None).unwrap_or(0L),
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
  let mutation : @collaboration.IssueMutation = match action {
    Edit(input) =>
      Edit(EditVersion(input.edit_version.0), {
        title: input.title,
        description: if input.description is Some(text) {
          Some(issue_markdown(pool, root, scope, actor, delegated_token, text))
        } else {
          None
        },
        assignee: @v1.patch(input.assignee, value => value.0),
      })
    Comment(input) =>
      Comment(
        CommentBody(
          issue_markdown(pool, root, scope, actor, delegated_token, input.body),
        ),
      )
    Close(input) => Close(EditVersion(input.edit_version.0))
    Reopen(input) => Reopen(EditVersion(input.edit_version.0))
  }
  @collaboration.mutate_issue(
    pool,
    scope,
    actor,
    id,
    mutation,
    delegated_token?,
  )
}
