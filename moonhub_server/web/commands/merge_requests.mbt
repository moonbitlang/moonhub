///|
pub type MergeAction = MergeOperation[@v1.InlineComment]

///|
pub(all) enum MergeOperation[InlineInput] {
  Comment(@v1.MergeComment)
  Inline(InlineInput)
  Review(@v1.ReviewRequest)
  Invite(@v1.RequestReviewer)
  Reply(@v1.DiscussionReply)
  Resolve(@v1.ChangeDiscussionState)
  ReopenDiscussion(@v1.ChangeDiscussionState)
  Edit(@v1.MergeRequestEdit)
  DeleteComment(@v1.ChangeComment)
  RestoreComment(@v1.ChangeComment)
  Merge(@v1.MergeRequestAction)
  Jump(@v1.MergeRequestAction)
  Dequeue(@v1.DequeueMerge)
  ApproveChecks(@v1.ApproveChecks)
  Reopen(@v1.ChangeStatus)
  Close(@v1.ChangeStatus)
  Draft(@v1.ChangeStatus)
  Ready(@v1.ChangeStatus)
}

///|
pub(all) enum MergeResult {
  Updated(@collaboration.MergeRequest)
  Created(@collaboration.MergeDiscussion)
  Changed(@collaboration.MergeDiscussion, Int64?)
}

///|
pub async fn create_mr(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  token : String,
  input : @v1.CreateMergeRequest,
) -> @collaboration.MergeRequest {
  let description = @attachments.prepare_markdown(
    pool,
    root,
    scope,
    actor,
    input.description.unwrap_or(""),
  )
  @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
    let actor = @identity.authenticate_access_token(pool, token, "write")
    @collaboration.create_merge_request(
      pool,
      scope,
      dir,
      actor,
      input.title,
      description,
      input.source,
      input.target,
      input.draft.unwrap_or(false),
      issue?=input.issue,
      authorize_checks=false,
    )
  })
}

///|
async fn prepare_inline(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  id : Int64,
  executor : @gitops.DiffExecutor,
  input : @v1.InlineComment,
) -> @collaboration.PreparedDiscussion {
  let selection = @gitops.diff_selection(
    input.document_id,
    input.file_id,
    input.hunk_id,
    input.diff_page.map(p => p.0),
    mode=input.mode,
    ignore_comments=input.ignore_comments.map(b => b.to_string()),
    ignore_tests=input.ignore_tests.map(b => b.to_string()),
    context_lines=input.context_lines.map(n => n.0),
  )
  let mr = @collaboration.require_merge_request(pool, scope, id)
  let body = @attachments.prepare_markdown(pool, root, scope, actor, input.body)
  let (reader, dir) = @repository.open_repository_read(
    pool,
    root,
    Some(actor),
    scope,
  )
  defer reader.close()
  @collaboration.prepare_anchored_merge_discussion(
    pool,
    scope,
    actor,
    mr,
    dir,
    input.version.0,
    input.commit.filter(s => !s.is_empty()),
    input.path,
    input.side,
    input.start_line.0,
    input.end_line.unwrap_or(input.start_line).0,
    body,
    structured?=selection.map(s => (executor, s)),
  )
}

///|
pub async fn change_mr(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  token : String,
  id : Int64,
  executor : @gitops.DiffExecutor,
  action : MergeAction,
) -> MergeResult {
  let markdown = async fn(text : String) {
    @attachments.prepare_markdown(pool, root, scope, actor, text)
  }
  let action : MergeOperation[@collaboration.PreparedDiscussion] = match
    action {
    Inline(input) =>
      Inline(prepare_inline(pool, root, scope, actor, id, executor, input))
    Comment(input) => Comment({ ..input, body: markdown(input.body), })
    Reply(input) => Reply({ ..input, body: markdown(input.body), })
    Review(input) =>
      Review({
        ..input,
        body: if input.body is Some(body) {
          Some(markdown(body))
        } else {
          None
        },
      })
    Edit(input) =>
      Edit({
        ..input,
        description: if input.description is Some(text) {
          Some(markdown(text))
        } else {
          None
        },
      })
    Invite(x) => Invite(x)
    Resolve(x) => Resolve(x)
    ReopenDiscussion(x) => ReopenDiscussion(x)
    DeleteComment(x) => DeleteComment(x)
    RestoreComment(x) => RestoreComment(x)
    Merge(x) => Merge(x)
    Jump(x) => Jump(x)
    Dequeue(x) => Dequeue(x)
    ApproveChecks(x) => ApproveChecks(x)
    Reopen(x) => Reopen(x)
    Close(x) => Close(x)
    Draft(x) => Draft(x)
    Ready(x) => Ready(x)
  }
  let permission = match action {
    Merge(_) | Jump(_) => "merge"
    ApproveChecks(_) => "execute"
    _ => "write"
  }
  let comparison = match action {
    Merge(x) | Jump(x) => Some(x.version)
    ApproveChecks(x) => Some(x.version)
    Review(x) if x.decision != Comment => Some(x.version)
    _ => None
  }
  @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
    let actor = @identity.authenticate_access_token(pool, token, permission)
    let mr = @collaboration.require_merge_request(pool, scope, id)
    if comparison is Some(version) {
      @collaboration.require_current_merge_comparison(pool, dir, mr, version.0)
      ignore(@identity.authenticate_access_token(pool, token, permission))
    }
    match action {
      Inline(prepared) => {
        let did = @collaboration.create_prepared_merge_discussion(
          pool, scope, actor, mr, prepared,
        )
        return Created(
          @collaboration.merge_discussion(pool, scope, actor, mr, did),
        )
      }
      Reply(x) => {
        let reply = @collaboration.reply_merge_discussion(
          pool,
          scope,
          actor,
          mr,
          x.discussion.0,
          x.body,
        )
        return Changed(
          @collaboration.merge_discussion(
            pool,
            scope,
            actor,
            mr,
            x.discussion.0,
          ),
          Some(reply),
        )
      }
      Resolve(x) | ReopenDiscussion(x) => {
        @collaboration.set_merge_discussion_resolved(
          pool,
          scope,
          actor,
          mr,
          x.discussion.0,
          if action is Resolve(_) {
            Resolve(x.state_version)
          } else {
            Reopen(x.state_version)
          },
        )
        return Changed(
          @collaboration.merge_discussion(
            pool,
            scope,
            actor,
            mr,
            x.discussion.0,
          ),
          None,
        )
      }
      Edit(x) => {
        guard x.title is Some(_) ||
          x.description is Some(_) ||
          x.target is Some(_) else {
          raise @domain.BadRequest(
            message="MR edit requires title, description or target",
          )
        }
        @collaboration.update_merge_request(
          pool,
          scope,
          dir,
          actor,
          mr,
          x.title.unwrap_or(mr.title),
          x.description.unwrap_or(mr.description),
          x.target.unwrap_or(mr.target),
          x.edit_version,
        )
      }
      DeleteComment(x) | RestoreComment(x) =>
        @collaboration.set_merge_comment_deleted(
          pool,
          scope,
          actor,
          mr,
          x.comment.0,
          x.version.0,
          action is DeleteComment(_),
        )
      Comment(x) =>
        @collaboration.submit_merge_review(
          pool,
          actor,
          mr,
          x.version.0,
          Comment(x.body),
        )
      Review(x) =>
        @collaboration.submit_merge_review(
          pool,
          actor,
          mr,
          x.version.0,
          match x.decision {
            Approved => Approve(x.body.unwrap_or(""))
            ChangesRequested => RequestChanges(x.body.unwrap_or(""))
            Withdrawn => Withdraw(x.body.unwrap_or(""))
            Comment => Comment(x.body.unwrap_or(""))
          },
        )
      Invite(x) =>
        @collaboration.request_merge_review(
          pool,
          actor,
          scope,
          mr,
          x.reviewer,
          x.version.0,
        )
      Dequeue(x) =>
        @collaboration.dequeue_merge(
          pool,
          scope,
          dir,
          actor,
          id,
          x.queue_entry.0,
        )
      Merge(x) | Jump(x) =>
        @collaboration.enqueue_merge(
          pool,
          scope,
          actor,
          mr,
          x.version.0,
          jump_queue=action is Jump(_),
          edit_version=x.edit_version,
        )
      ApproveChecks(x) =>
        @collaboration.approve_merge_checks(pool, scope, actor, mr, x.version.0)
      Reopen(x) | Ready(x) => {
        let updated = @collaboration.activate_merge_request(
          pool,
          scope,
          dir,
          actor,
          mr,
          x.edit_version,
          if action is Reopen(_) {
            Reopen
          } else {
            MarkReady
          },
        )
        // Repository API tokens may change metadata without granting CI access.
        @collaboration.prepare_merge_checks(pool, scope, updated)
        return Updated(updated)
      }
      Close(x) | Draft(x) =>
        @collaboration.edit_merge_request(
          pool,
          scope,
          actor,
          mr,
          if action is Close(_) {
            Close
          } else {
            Draft
          },
          expected=x.edit_version,
        )
    }
    Updated(@collaboration.require_merge_request(pool, scope, id))
  })
}
