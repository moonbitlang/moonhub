///|
pub(all) suberror MergeConflict {
  MergeConflict(code~ : String, message~ : String)
}

///|
pub async fn mr_range(
  dir : String,
  pool : @database.Database,
  mr : @collaboration.MergeRequest,
  base : String?,
  head : String?,
  target : String?,
  target_sha : String?,
) -> @collaboration.MergeRevision {
  match (base, head, target) {
    (None, None, None) if target_sha is None =>
      @collaboration.current_comparison(mr)
    (Some(base), Some(head), Some(target)) => {
      guard @gitops.valid_commit_sha(base) &&
        @gitops.valid_commit_sha(head) &&
        !target.is_empty() else {
        raise @domain.BadRequest(message="invalid comparison coordinates")
      }
      @collaboration.merge_range(pool, dir, mr, base, head, target, target_sha?)
    }
    _ =>
      raise @domain.BadRequest(
        message="base_sha, head_sha and target are required together",
      )
  }
}

///|
pub type MergeAction = MergeOperation[@v1.InlineComment]

///|
pub fn[InlineInput] MergeOperation::required_permission(
  self : MergeOperation[InlineInput],
) -> String {
  match self {
    Merge(_) | Jump(_) => "merge"
    ApproveChecks(_) => "execute"
    _ => "write"
  }
}

///|
pub fn merge_action_permission(action : String) -> String {
  match action {
    "merge" | "jump-queue" => "merge"
    "approve-checks" => "execute"
    _ => "write"
  }
}

///|
pub(all) enum MergeOperation[InlineInput] {
  Comment(@v1.MergeComment)
  Inline(InlineInput)
  Review(@v1.ReviewRequest)
  Invite(@v1.RequestReviewInput)
  RemoveReviewer(@v1.RequestReviewer)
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
  cas? : @cas.Service,
) -> @collaboration.MergeRequest {
  let description = @attachments.prepare_markdown(
    pool,
    root,
    scope,
    actor,
    input.description.unwrap_or(""),
    cas?,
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
      assignee?=input.assignee.bind(value => value.0),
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
  cas? : @cas.Service,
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
  let body = @attachments.prepare_markdown(
    pool,
    root,
    scope,
    actor,
    input.body,
    cas?,
  )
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
    Coordinates(
      input.base_sha.0.0,
      input.head_sha.0.0,
      input.target,
      input.target_sha.map(id => id.0.0),
    ),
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
  cas? : @cas.Service,
) -> MergeResult {
  @collaboration.with_range_retry(() => {
    apply_mr_change(pool, root, scope, actor, token, id, executor, action, cas?)
  }) catch {
    @collaboration.ObservationConflict(field~, message~) => {
      let code = match field {
        Head => "stale_head"
        Target => "stale_target"
        Base => "stale_base"
        Generation => "stale_generation"
        EditVersion => "stale_edit_version"
        Comparison => "stale_comparison"
      }
      raise MergeConflict(code~, message~)
    }
    err => raise err
  }
}

///|
async fn apply_mr_change(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  token : String,
  id : Int64,
  executor : @gitops.DiffExecutor,
  action : MergeAction,
  cas? : @cas.Service,
) -> MergeResult {
  let markdown = async fn(text : String) {
    @attachments.prepare_markdown(pool, root, scope, actor, text, cas?)
  }
  let action : MergeOperation[@collaboration.PreparedDiscussion] = match
    action {
    Inline(input) =>
      Inline(
        prepare_inline(pool, root, scope, actor, id, executor, input, cas?),
      )
    Comment(input) => Comment({ body: markdown(input.body), })
    Reply(input) =>
      Reply({ discussion: input.discussion, body: markdown(input.body), })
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
    RemoveReviewer(x) => RemoveReviewer(x)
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
  let permission = action.required_permission()
  @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
    let actor = @identity.authenticate_access_token(pool, token, permission)
    let mr = @collaboration.require_merge_request(pool, scope, id)
    if action is ApproveChecks(grant) {
      guard mr.head_sha == Some(grant.sha.0.0) else {
        raise MergeConflict(
          code="stale_head",
          message="The pull request head changed. Review the new head before retrying.",
        )
      }
      guard mr.target == grant.target else {
        raise MergeConflict(
          code="stale_target",
          message="The pull request target changed. Confirm the target before retrying.",
        )
      }
      if mr.check_generation != grant.check_generation.0 {
        raise MergeConflict(
          code="stale_authorization",
          message="Execution authorization changed. Confirm the new check generation.",
        )
      }
      @collaboration.require_current_merge_comparison(pool, dir, mr) catch {
        @domain.StaleVersion(message~) =>
          raise MergeConflict(code="stale_comparison", message~)
        err => raise err
      }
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
          x.target is Some(_) ||
          x.assignee is Some(_) else {
          raise @domain.BadRequest(
            message="MR edit requires title, description, target or assignee",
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
          assignee=match x.assignee {
            None => Unchanged
            Some(Nullable(None)) => Clear
            Some(Nullable(Some(id))) => Set(id)
          },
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
      Comment(x) => @collaboration.submit_merge_comment(pool, actor, mr, x.body)
      Review(x) =>
        @collaboration.submit_merge_review(
          pool,
          scope,
          dir,
          actor,
          id,
          {
            head_sha: x.commit_id.0.0,
            target: x.target,
            merge_base_sha: x.merge_base_sha.0.0,
            check_generation: x.check_generation.0,
          },
          match x.decision {
            Approved => Approve(x.body.unwrap_or(""))
            ChangesRequested => RequestChanges(x.body.unwrap_or(""))
            Withdrawn => Withdraw(x.body.unwrap_or(""))
            Comment => Comment(x.body.unwrap_or(""))
          },
          write_token=token,
        )
      Invite(x) =>
        match (x.reviewer, x.team_slug) {
          (Some(reviewer), None) =>
            @collaboration.request_merge_review(
              pool, actor, scope, mr, reviewer,
            )
          (None, Some(team_slug)) =>
            @collaboration.request_merge_team_review(
              pool, actor, scope, mr, team_slug,
            )
          _ =>
            raise @domain.BadRequest(
              message="specify either reviewer or team_slug",
            )
        }
      RemoveReviewer(x) =>
        @collaboration.remove_merge_review_request(
          pool,
          actor,
          scope,
          mr,
          x.reviewer,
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
          dir,
          actor,
          id,
          {
            range: {
              head_sha: x.sha.0.0,
              target: x.target,
              merge_base_sha: x.merge_base_sha.0.0,
              check_generation: x.check_generation.0,
            },
            edit_version: x.edit_version,
          },
          jump_queue=action is Jump(_),
          merge_token=token,
        )
      ApproveChecks(_) =>
        @collaboration.approve_merge_checks(pool, scope, dir, actor, mr)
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
        @collaboration.prepare_merge_checks(pool, scope, dir, updated)
        return Updated(updated)
      }
      Close(x) | Draft(x) =>
        @collaboration.edit_merge_request(
          pool,
          scope,
          actor,
          mr,
          if action is Close(_) {
            Close(dir)
          } else {
            Draft(dir)
          },
          expected=x.edit_version,
        )
    }
    Updated(@collaboration.require_merge_request(pool, scope, id))
  })
}

///|
pub async fn mr_commits(
  dir : String,
  revision : @collaboration.MergeRevision,
  comparison : @gitops.RevisionComparison,
  page : Int64,
) -> @v1.PageResponse[@v1.CommitSummary] {
  let commits = match comparison.commit {
    Some(commit) => if page == 1L { [commit] } else { [] }
    None => @gitops.revision_commits(dir, revision, page)
  }
  let has_more = commits.length() > 100
  if has_more {
    ignore(commits.pop())
  }
  {
    items: commits.map(c => @v1.CommitSummary::{
      sha: @v1.CommitId::parse(c.hash),
      subject: c.subject,
      author: c.author,
      date: c.committed_at,
    }),
    has_more,
  }
}
