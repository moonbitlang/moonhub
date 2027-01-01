///|
// Only plain comments can be hidden. Review decisions and lifecycle events
// remain audit history; hiding a comment must never change merge readiness.
pub async fn set_merge_comment_deleted(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  comment_id : Int64,
  version : Int64,
  deleted : Bool,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  pool.with_transaction(tx => {
    let row = @store.comment(tx, comment_id, mr.id)
    guard row is Some(row) else {
      raise @domain.NotFound(message="comment not found")
    }
    let kind : String = row.kind
    guard kind == "comment" || kind == "comment_deleted" else {
      raise @domain.BadRequest(
        message="only plain comments can be deleted or restored",
      )
    }
    guard (row.actor_id : @domain.UserId?) == Some(actor.id) ||
      @identity.can_manage_team_tx(tx, actor, scope.team_id) else {
      raise @domain.Forbidden(
        message="only the comment author or a team administrator may delete or restore this comment",
      )
    }
    guard (row.version : Int64) == version else {
      raise @domain.StaleVersion(
        message="comment version changed; reload before saving",
      )
    }
    let next = if deleted { "comment_deleted" } else { "comment" }
    if kind == next {
      return
    }
    // Keep the recovery copy in the private repository audit. Clear the
    // public activity body so older readers cannot disclose deleted text.
    let body : String = if deleted {
      row.body
    } else {
      @repo_db.deleted_body(tx, scope.id, comment_id, mr.id)
    }
    ignore(
      @store.replace_comment(
        tx,
        next,
        if deleted {
          ""
        } else {
          body
        },
        comment_id,
        mr.id,
      ),
    )
    @repo_db.record_comment_change(
      tx,
      scope.id,
      actor.id,
      mr.id,
      comment_id,
      version,
      deleted,
      body,
    )
  })
}

///|
// Only the original author may edit a published plain comment, preserving its
// permalink, code anchor, and replies while checking the observed version.
pub async fn edit_merge_comment(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  comment_id : Int64,
  version : Int64,
  body : String,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  guard !body.trim().is_empty() && body.length() <= 20000 else {
    raise @domain.BadRequest(message="comment must be 1 to 20000 characters")
  }
  pool.with_transaction(tx => {
    let row = @store.comment(tx, comment_id, mr.id)
    guard row is Some(row) else {
      raise @domain.NotFound(message="comment not found")
    }
    guard row.kind == "comment" else {
      raise @domain.BadRequest(message="only plain comments can be edited")
    }
    guard row.actor_id == Some(actor.id) else {
      raise @domain.Forbidden(
        message="only the comment author may edit this comment",
      )
    }
    guard row.version == version else {
      raise @domain.StaleVersion(
        message="comment version changed; reload before saving",
      )
    }
    ignore(@store.update_comment_body(tx, body, comment_id, mr.id))
    @attachments.replace_references(
      tx,
      scope.id,
      actor.id,
      MergeComment(comment_id),
      body,
    )
  })
}
