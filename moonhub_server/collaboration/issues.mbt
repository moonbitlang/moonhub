///|
fn validate_issue_content(title : String, description : String) -> Unit raise {
  guard !title.trim().is_empty() &&
    title.length() <= 200 &&
    description.length() <= 20000 else {
    raise @domain.BadRequest(
      message="title must be 1-200 characters and description at most 20000 characters",
    )
  }
}

///|
async fn validate_issue_assignee(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  id : @domain.UserId?,
) -> Unit {
  guard id is Some(id) else { return }
  guard @store.eligible_assignee(tx, scope.team_id, id) is Some(_) else {
    raise @domain.BadRequest(
      message="assignee must be an active member of this team",
    )
  }
}

///|
async fn authorize_issue_write(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  token : String?,
) -> Unit {
  let current = if token is Some(token) {
    let (current, bound) = @identity.authenticate_repository_token_tx(
      tx,
      token,
      "write",
      scope.repo,
    )
    guard current.id == actor.id && bound == Some(scope.id) else {
      raise @domain.NotFound(message="repository not found or access denied")
    }
    current
  } else {
    actor
  }
  let target = @repository.repository_scope_tx(
    tx,
    current,
    scope.repo,
    operation=Write,
  )
  guard target.id == scope.id && target.team_id == scope.team_id else {
    raise @domain.NotFound(message="repository has changed")
  }
}

///|
async fn can_change_issue_tx(
  tx : @database.DbTransaction,
  actor_id : @domain.UserId,
  author_id : @domain.UserId,
  team_id : Int64,
) -> Bool {
  @store.issue_access(tx, team_id, actor_id, author_id) is Some(_)
}

///|
pub async fn create_issue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  title : String,
  description : String,
  assignee : @domain.UserId?,
  delegated_token? : String,
) -> IssueNumber {
  let title = title.trim().to_owned()
  pool.with_client(client => {
    client.with_transaction(tx => {
      authorize_issue_write(tx, scope, actor, delegated_token)
      validate_issue_content(title, description)
      validate_issue_assignee(tx, scope, assignee)
      let row = @store.next_issue(tx, scope.id)
      let number : IssueNumber = row.number
      let row = @store.insert_issue(
        tx,
        scope.id,
        number,
        actor.id,
        title,
        description,
        assignee,
      )
      let id : Int64 = row.id
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        Issue(id),
        description,
      )
      ignore(@store.open_issue(tx, id, actor.id))
      number
    })
  })
}

///|
pub type EditVersion = @ids.IssueEditVersion

///|
pub(all) struct CommentBody(String)

///|
pub(all) struct IssueChanges {
  title : String?
  description : String?
  assignee : @core.Patch[@domain.UserId]
}

///|
pub(all) enum IssueMutation {
  Edit(EditVersion, IssueChanges)
  Comment(CommentBody)
  Close(EditVersion)
  Reopen(EditVersion)
}

///|
pub async fn mutate_issue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  number : IssueNumber,
  mutation : IssueMutation,
  delegated_token? : String,
) -> Issue {
  pool.with_client(client => {
    client.with_transaction(tx => {
      authorize_issue_write(tx, scope, actor, delegated_token)
      guard @store.lock_issue(tx, scope.id, number) is Some(row) else {
        raise @domain.NotFound(message="issue not found")
      }
      let issue = row
      let action = match mutation {
        Comment(_) => "comment"
        Edit(_, _) => "edit"
        Close(_) => "close"
        Reopen(_) => "reopen"
      }
      match mutation {
        Comment(CommentBody(body)) => {
          guard !body.trim().is_empty() && body.length() <= 20000 else {
            raise @domain.BadRequest(
              message="comment must contain 1-20000 characters",
            )
          }
          let comment_id : Int64 = @store.insert_issue_comment(
            tx,
            issue.id,
            actor.id,
            body,
          )
          @attachments.replace_references(
            tx,
            scope.id,
            actor.id,
            IssueComment(comment_id),
            body,
          )
          let _ = @store.touch_issue(tx, issue.id)
        }
        Edit(expected, _) | Close(expected) | Reopen(expected) => {
          guard can_change_issue_tx(
            tx,
            actor.id,
            issue.author_id,
            scope.team_id,
          ) else {
            raise @domain.Forbidden(
              message="only the author or a team administrator may change this issue",
            )
          }
          guard expected == issue.edit_version else {
            raise @domain.StaleVersion(
              message="this issue changed; reload before saving",
            )
          }
          if mutation is Edit(_, changes) {
            let title = changes.title.unwrap_or(issue.title).trim().to_owned()
            let description = changes.description.unwrap_or(issue.description)
            let assignee = changes.assignee.apply(issue.assignee_id)
            validate_issue_content(title, description)
            validate_issue_assignee(tx, scope, assignee)
            let _ = @store.edit_issue(
              tx,
              title,
              description,
              assignee,
              issue.id,
            )
            @attachments.replace_references(
              tx,
              scope.id,
              actor.id,
              Issue(issue.id.0),
              description,
            )
            if assignee != issue.assignee_id && assignee is Some(_) {
              let _ = @store.record_edit(tx, issue.id, actor.id)
            }
          } else {
            let status = if mutation is Close(_) { "closed" } else { "open" }
            let _ = @store.set_issue_status(tx, status, issue.id)
          }
          let _ = @store.record_issue_activity(
            tx,
            issue.id,
            actor.id,
            action,
            if mutation is Edit(_, _) {
              "Updated title, description or assignee."
            } else {
              ""
            },
          )
        }
      }
      @store.updated_issue(tx, scope.id, number)
    })
  })
}
