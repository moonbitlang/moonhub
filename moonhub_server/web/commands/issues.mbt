///|
pub(all) enum IssueAction {
  Edit(@v1.EditIssue)
  Comment(@v1.IssueComment)
  Close(@v1.ChangeIssueStatus)
  Reopen(@v1.ChangeIssueStatus)
}

///|
async fn issue_markdown(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  token : String?,
  text : String,
  existing_issue? : @v1.IssueNumber,
  cas? : @cas.Service,
) -> String {
  // Repository-bound credentials cannot upload inline attachments.
  if token is Some(_) {
    text
  } else {
    // Inline images are persisted before the mutation transaction starts.
    if existing_issue is Some(number) {
      ignore(@collaboration.require_issue(pool, scope, number))
    }
    @attachments.prepare_markdown(pool, root, scope, actor, text, cas?)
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
  cas? : @cas.Service,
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
      cas?,
    ),
    @v1.patch(input.assignee, id => id).apply(None),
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
  id : @v1.IssueNumber,
  action : IssueAction,
  delegated_token? : String,
  cas? : @cas.Service,
) -> @collaboration.Issue {
  let mutation : @collaboration.IssueMutation = match action {
    Edit(input) =>
      Edit(input.edit_version, {
        title: input.title,
        description: if input.description is Some(text) {
          Some(
            issue_markdown(
              pool,
              root,
              scope,
              actor,
              delegated_token,
              text,
              existing_issue=id,
              cas?,
            ),
          )
        } else {
          None
        },
        assignee: @v1.patch(input.assignee, value => value),
      })
    Comment(input) =>
      Comment(
        CommentBody(
          issue_markdown(
            pool,
            root,
            scope,
            actor,
            delegated_token,
            input.body,
            existing_issue=id,
            cas?,
          ),
        ),
      )
    Close(input) => Close(input.edit_version)
    Reopen(input) => Reopen(input.edit_version)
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
