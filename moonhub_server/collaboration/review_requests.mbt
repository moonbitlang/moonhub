///|
pub type Reviewer = @v1.Reviewer

///|
pub async fn review_candidates(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> Array[IssueAssignee] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Read)
  pool.with_client(client => {
    @store.reviewers(client, scope.id, mr.author_id).map(row => {
      id: row.id,
      display_name: row.display_name,
      name_key: row.name_key,
    })
  })
}

///|
pub async fn review_requests(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> Array[Reviewer] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Read)
  pool.with_client(client => @store.requests(client, scope.id, mr.id))
}

///|
// The caller holds the repository write lock, as for every MR mutation.
pub async fn request_merge_review(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  reviewer : @domain.UserId,
  version : Int64,
) -> Unit {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard actor.id == mr.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a team administrator may request reviews",
    )
  }
  require_mutable_merge(mr)
  let reload_message = "reload the current ready merge request before requesting a review"
  guard mr.version == version else {
    raise @domain.StaleVersion(message=reload_message)
  }
  guard mr.status == "open" && !mr.draft else {
    raise @domain.BadRequest(message=reload_message)
  }
  guard reviewer != mr.author_id else {
    raise @domain.BadRequest(
      message="the author cannot review their own merge request",
    )
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard @store.check_review_version(tx, mr.id, scope.id, version) is Some(_) else {
        raise @domain.StaleVersion(
          message="merge request changed; reload before requesting a review",
        )
      }
      guard @store.can_review(tx, reviewer, scope.id) is Some(_) else {
        raise @domain.BadRequest(
          message="reviewer must be an active repository contributor",
        )
      }
      let count : Int64 = @store.review_count(tx, mr.id, reviewer)
      guard count < 16L else {
        raise @domain.BadRequest(
          message="a merge request may have at most 16 requested reviewers",
        )
      }
      // Repeated submission of an outstanding request is idempotent. A completed
      // request can be deliberately sent again without clearing its review gate.
      ignore(@store.request_review(tx, mr.id, reviewer, actor.id, version))
    })
  })
}
