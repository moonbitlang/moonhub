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
  id : Int64,
) -> Unit {
  guard id == 0L ||
    tx.query_opt(
      "SELECT u.id FROM \"user\" AS u JOIN team_member AS tm ON tm.user_id = u.id WHERE tm.team_id = ? AND u.id = ? AND u.status = 'active'",
      params=[scope.team_id, id],
    )
    is Some(_) else {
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
  token : String,
) -> Unit {
  let (current, bound) = @identity.authenticate_repository_token_tx(
    tx,
    token,
    "write",
    scope.repo,
  )
  let target = @repository.repository_scope_tx(
    tx,
    current,
    scope.repo,
    operation=Write,
  )
  guard current.id == actor.id &&
    bound == Some(scope.id) &&
    target.id == scope.id else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
}

///|
async fn can_change_issue_tx(
  tx : @database.DbTransaction,
  actor_id : @domain.UserId,
  author_id : @domain.UserId,
  team_id : Int64,
) -> Bool {
  tx.query_opt(
    (
      #|SELECT u.id
      #|FROM "user" AS u
      #|LEFT JOIN team_member AS m ON m.team_id = ? AND m.user_id = u.id
      #|WHERE u.id = ? AND u.status = 'active'
      #|  AND (u.id = ? OR u.is_site_admin = 1 OR m.role IN ('owner', 'admin'))
    ),
    params=[team_id, actor_id, author_id],
  )
  is Some(_)
}

///|
pub async fn create_issue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  title : String,
  description : String,
  assignee : Int64,
  delegated_token? : String,
) -> Int64 {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  let title = title.trim().to_owned()
  validate_issue_content(title, description)
  pool.with_client(client => {
    client.with_transaction(tx => {
      @repository.require_current_scope_tx(tx, scope)
      if delegated_token is Some(token) {
        authorize_issue_write(tx, scope, actor, token)
      }
      validate_issue_assignee(tx, scope, assignee)
      let row = tx.query_one(
        "SELECT COALESCE(MAX(number), 0) + 1 AS number FROM issue WHERE repository_id = ?",
        params=[scope.id],
      )
      let number : Int64 = row.get_name("number")
      let row = tx.query_one(
        "INSERT INTO issue (repository_id, number, author_id, title, description, assignee_id) VALUES (?, ?, ?, ?, ?, NULLIF(CAST(? AS BIGINT), 0)) RETURNING id",
        params=[scope.id, number, actor.id, title, description, assignee],
      )
      let id : Int64 = row.get_name("id")
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        Issue(id),
        description,
      )
      ignore(
        tx.execute(
          "INSERT INTO issue_activity (issue_id, actor_id, kind) VALUES (?, ?, 'opened')",
          params=[id, actor.id],
        ),
      )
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
  assignee : @core.Patch[Int64]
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
  number : Int64,
  mutation : IssueMutation,
  delegated_token? : String,
) -> Issue {
  pool.with_client(client => {
    client.with_transaction(tx => {
      @repository.require_current_scope_tx(tx, scope)
      if delegated_token is Some(token) {
        authorize_issue_write(tx, scope, actor, token)
      }
      let current = @repository.repository_scope_tx(
        tx,
        actor,
        scope.repo,
        operation=Write,
      )
      guard current.id == scope.id else {
        raise @domain.NotFound(message="repository not found or access denied")
      }
      let query = "\{issue_select} WHERE i.repository_id = ? AND i.number = ?"
      guard tx.query_opt(query + " FOR UPDATE OF i", params=[scope.id, number])
        is Some(row) else {
        raise @domain.NotFound(message="issue not found")
      }
      let issue = Issue::from_row(row)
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
          let comment_id : Int64 = tx
            .query_one(
              "INSERT INTO issue_activity (issue_id, actor_id, kind, body) VALUES (?, ?, 'comment', ?) RETURNING id",
              params=[issue.id, actor.id, body],
            )
            .get_name("id")
          @attachments.replace_references(
            tx,
            scope.id,
            actor.id,
            IssueComment(comment_id),
            body,
          )
          let _ = tx.execute(
            "UPDATE issue SET updated_at = datetime('now') WHERE id = ?",
            params=[issue.id],
          )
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
            let assignee = changes.assignee
              .apply(Some(issue.assignee_id))
              .unwrap_or(0L)
            validate_issue_content(title, description)
            validate_issue_assignee(tx, scope, assignee)
            let _ = tx.execute(
              "UPDATE issue SET title = ?, description = ?, assignee_id = NULLIF(CAST(? AS BIGINT), 0), edit_version = edit_version + 1, updated_at = datetime('now') WHERE id = ?",
              params=[title, description, assignee, issue.id],
            )
            @attachments.replace_references(
              tx,
              scope.id,
              actor.id,
              Issue(issue.id.0),
              description,
            )
            if assignee != issue.assignee_id && assignee != 0L {
              let _ = tx.execute(
                "INSERT INTO issue_activity (issue_id, actor_id, kind) VALUES (?, ?, 'assigned')",
                params=[issue.id, actor.id],
              )
            }
          } else {
            let status = if mutation is Close(_) { "closed" } else { "open" }
            let _ = tx.execute(
              "UPDATE issue SET status = ?, closed_at = CASE WHEN ? = 'closed' THEN datetime('now') ELSE NULL END, edit_version = edit_version + 1, updated_at = datetime('now') WHERE id = ?",
              params=[status, status, issue.id],
            )
          }
          let _ = tx.execute(
            "INSERT INTO issue_activity (issue_id, actor_id, kind, body) VALUES (?, ?, ?, ?)",
            params=[
              issue.id,
              actor.id,
              action,
              if mutation is Edit(_, _) {
                "Updated title, description or assignee."
              } else {
                ""
              },
            ],
          )
        }
      }
      Issue::from_row(tx.query_one(query, params=[scope.id, number]))
    })
  })
}
