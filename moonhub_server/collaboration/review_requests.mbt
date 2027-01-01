///|
pub type Reviewer = @v1.Reviewer

///|
pub using @store {type ReviewTeamCandidate}

///|
pub async fn review_team_candidates(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> Array[ReviewTeamCandidate] {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Read)
  @store.review_team_candidates(pool, scope.id, mr.author_id)
}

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
  @store.reviewers(pool, scope.id, mr.author_id).map(row => {
    id: row.id,
    display_name: row.display_name,
    name_key: row.name_key,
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
  @store.requests(pool, scope.id, mr.id)
}

///|
// The caller holds the repository write lock, as for every MR mutation.
pub async fn request_merge_review(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  reviewer : @domain.UserId,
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
  guard mr.status == "open" && !mr.draft else {
    raise @domain.BadRequest(message=reload_message)
  }
  guard reviewer != mr.author_id else {
    raise @domain.BadRequest(
      message="the author cannot review their own merge request",
    )
  }
  pool.with_transaction(tx => {
    guard @store.ready_for_review(tx, mr.id, scope.id) is Some(_) else {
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
    ignore(@store.request_review(tx, mr.id, reviewer, actor.id))
  })
}

///|
fn normalize_team_review_slug(raw : String, org_key : String) -> String raise {
  let trimmed = raw.trim().to_owned()
  let stripped = match trimmed.strip_prefix("@") {
    Some(rest) => rest.to_owned()
    None => trimmed
  }
  let slug = match stripped.split_once("/") {
    Some((prefix, rest)) => {
      guard prefix.to_lower() == org_key.to_lower() else {
        raise @domain.BadRequest(
          message="team must belong to the repository organization",
        )
      }
      rest.to_owned()
    }
    None => stripped
  }
  let normalized = slug.trim().to_owned().to_lower()
  guard !normalized.is_empty() && !normalized.contains("/") else {
    raise @domain.BadRequest(message="invalid team slug")
  }
  normalized
}

///|
// The caller holds the repository write lock, as for every MR mutation.
pub async fn request_merge_team_review(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  team_slug : String,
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
  guard mr.status == "open" && !mr.draft else {
    raise @domain.BadRequest(message=reload_message)
  }
  pool.with_transaction(tx => {
    guard @store.ready_for_review(tx, mr.id, scope.id) is Some(_) else {
      raise @domain.StaleVersion(
        message="merge request changed; reload before requesting a review",
      )
    }
    guard @store.repo_organization(tx, scope.id) is Some((org_id, org_key)) else {
      raise @domain.BadRequest(
        message="team review requests are only supported for organization repositories",
      )
    }
    let slug = normalize_team_review_slug(team_slug, org_key)
    guard @store.find_org_team_id(tx, org_id, slug) is Some(team_id) else {
      raise @domain.NotFound(
        message="team not found in repository organization",
      )
    }
    guard @store.team_has_repo_access(tx, team_id, org_id, scope.id) else {
      raise @domain.BadRequest(
        message="team does not have access to this repository",
      )
    }
    let eligible = @store.team_eligible_reviewers(
      tx,
      team_id,
      org_id,
      scope.id,
      mr.author_id,
    )
    guard !eligible.is_empty() else {
      raise @domain.BadRequest(
        message="team has no eligible repository reviewers",
      )
    }
    let existing = @store.existing_review_user_ids(tx, mr.id)
    let mut new_slots = 0L
    for uid in eligible {
      if !existing.contains(uid) {
        new_slots += 1L
      }
    }
    guard existing.length().to_int64() + new_slots <= 16L else {
      raise @domain.BadRequest(
        message="a merge request may have at most 16 requested reviewers",
      )
    }
    for reviewer in eligible {
      ignore(
        @store.request_review(
          tx,
          mr.id,
          reviewer,
          actor.id,
          via_team_id=team_id,
        ),
      )
    }
  })
}

///|
// Remove a requested reviewer slot without deleting any submitted reviews or
// comments. Frees capacity against the 16-reviewer cap and stops future
// revisions from reactivating the invitation.
pub async fn remove_merge_review_request(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  reviewer : @domain.UserId,
) -> Unit {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard actor.id == mr.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a team administrator may manage reviewers",
    )
  }
  require_mutable_merge(mr)
  guard mr.status == "open" else {
    raise @domain.BadRequest(
      message="reload the current open merge request before removing a reviewer",
    )
  }
  pool.with_transaction(tx => {
    guard @store.open_merge_for_review_management(tx, mr.id, scope.id)
      is Some(_) else {
      raise @domain.StaleVersion(
        message="merge request changed; reload before removing a reviewer",
      )
    }
    ignore(@store.remove_review_request(tx, mr.id, reviewer))
  })
}
