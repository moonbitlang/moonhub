///|
pub async fn refresh_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : MergeRequest,
) -> MergeRequest {
  if mr.status != "open" ||
    mr.job_status == "pending" ||
    mr.job_status == "running" {
    return mr
  }
  let comparison = @gitops.compare_branches(git_dir, mr.source, mr.target)
  let mut source_changed = false
  if mr.version > 0L {
    let previous = merge_revision(pool, mr)
    source_changed = previous.source_sha != comparison.source_sha
    if previous.source_sha == comparison.source_sha &&
      previous.target_sha == comparison.target_sha &&
      previous.target_branch == mr.target {
      // Bind a pending reopen to the first observed source, even when its
      // refs are unchanged. A later push must become synchronize independently
      // of when the Pipeline worker next discovers workflows.
      pool.with_client(client => {
        client.with_transaction(tx => finish_comparison(tx, mr, "current"))
      })
      return mr
    }
  }
  let revision = prepare_merge_revision(git_dir, mr, comparison)
  pool.with_client(client => {
    client.with_transaction(tx => {
      record_merge_revision(tx, mr, revision, source_changed)
      finish_comparison(tx, mr, "current")
    })
  })
  require_merge_request(pool, scope, mr.number)
}

///|
async fn record_merge_revision(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  revision : MergeRevision,
  source_changed : Bool,
) -> Unit {
  insert_merge_revision(tx, mr, revision)
  let version = revision.version
  let _ = @store.set_revision(tx, version, source_changed, mr.id)
  merge_activity(
    tx,
    { ..mr, version, },
    if mr.version == 0L {
      Some(mr.author_id)
    } else {
      None
    },
    if mr.version == 0L {
      "opened"
    } else {
      "updated"
    },
  )
}

///|
async fn prepare_merge_revision(
  git_dir : String,
  mr : MergeRequest,
  comparison : @gitops.Revision,
) -> MergeRevision {
  let revision = calculate_merge_revision(git_dir, mr, comparison)
  pin_merge_revision(git_dir, mr, revision)
  revision
}

///|
async fn calculate_merge_revision(
  git_dir : String,
  mr : MergeRequest,
  comparison : @gitops.Revision,
) -> MergeRevision {
  let (tree, reason) = (@gitops.merged_tree(git_dir, comparison), "") catch {
    @domain.BadRequest(message~) | @gitops.Failure(message~) => ("", message)
    err => raise err
  }
  {
    ..comparison,
    version: mr.version + 1L,
    merge_tree: tree,
    block_reason: reason,
  }
}

///|
// Keep reviewed objects reachable even after branch deletion or force-push.
async fn pin_merge_revision(
  git_dir : String,
  mr : MergeRequest,
  revision : MergeRevision,
) -> Unit {
  let tree = if revision.merge_tree.is_empty() {
    ""
  } else {
    "update refs/moonhub/mr/\{mr.id}/\{revision.version}/tree \{revision.merge_tree}\n"
  }
  ignore(
    @gitops.merge_git(
      git_dir,
      ["update-ref", "--stdin"],
      input="start\nverify refs/heads/\{mr.source} \{revision.source_sha}\nverify refs/heads/\{revision.target_branch} \{revision.target_sha}\nupdate refs/moonhub/mr/\{mr.id}/\{revision.version}/source \{revision.source_sha}\nupdate refs/moonhub/mr/\{mr.id}/\{revision.version}/target \{revision.target_sha}\n\{tree}prepare\ncommit\n",
    ),
  )
}

///|
async fn insert_merge_revision(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  revision : MergeRevision,
) -> Unit {
  ignore(
    @store.insert_revision(
      tx,
      mr.id,
      revision.version,
      revision.target_branch,
      revision.source_sha,
      revision.target_sha,
      revision.base_sha,
      revision.merge_tree,
      revision.block_reason,
    ),
  )
}

///|
pub async fn create_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  title : String,
  description : String,
  source : String,
  target : String,
  draft : Bool,
  issue? : IssueNumber,
  authorize_checks~ : Bool = true,
) -> MergeRequest {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  let title = title.trim().to_owned()
  guard !title.is_empty() &&
    title.length() <= 200 &&
    description.length() <= 20000 else {
    raise @domain.BadRequest(
      message="title must be 1-200 characters and description at most 20000 characters",
    )
  }
  guard !@gitops.is_merge_queue_branch(source) &&
    !@gitops.is_merge_queue_branch(target) else {
    raise @domain.BadRequest(
      message="merge queue branches cannot be used in pull requests",
    )
  }
  let comparison = @gitops.compare_branches(git_dir, source, target)
  let issue_id = if issue is Some(number) {
    Some(require_issue(pool, scope, number).id)
  } else {
    None
  }
  guard comparison.source_sha != comparison.base_sha else {
    raise @domain.BadRequest(message="source branch has no new commits")
  }
  let number : Int64 = pool.with_client(client => {
    client.with_transaction(tx => {
      guard @store.existing_merge(tx, scope.id, source, target) is None else {
        raise @domain.BadRequest(
          message="an open merge request already exists for these branches",
        )
      }
      let row = @store.next_merge(tx, scope.id)
      let number : Int64 = row.number
      let id : Int64 = @store.insert_merge(
        tx,
        scope.id,
        number,
        actor.id,
        title,
        description,
        source,
        target,
        draft,
        issue_id,
      )
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(id),
        description,
      )
      number
    })
  })
  // A failed initial comparison must not leave an invisible duplicate reservation.
  errdefer @async.protect_from_cancel(() => {
    pool.with_client(client => {
      let _ = @store.discard_merge(client, scope.id, number)
    })
  })
  let mr = require_merge_request(pool, scope, number)
  let revision = prepare_merge_revision(git_dir, mr, comparison)
  pool.with_client(client => {
    client.with_transaction(tx => {
      record_merge_revision(tx, mr, revision, false)
      finish_comparison(tx, mr, "current")
    })
  })
  let created = require_merge_request(pool, scope, number)
  if authorize_checks {
    prepare_merge_checks(pool, scope, created, actor~)
  } else {
    prepare_merge_checks(pool, scope, created)
  }
  created
}

///|
fn require_mutable_merge(mr : MergeRequest) -> Unit raise {
  guard mr.status != "merged" else {
    raise @domain.BadRequest(message="merge request is already merged")
  }
  guard mr.job_status != "pending" && mr.job_status != "running" else {
    raise @domain.BadRequest(message="a merge is already in progress")
  }
}

///|
async fn require_merge_editor(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected : @ids.MergeEditVersion,
  closing_queued~ : Bool = false,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  guard expected == mr.edit_version else {
    raise @domain.StaleVersion(
      message="merge request changed; reload before saving",
    )
  }
  if !closing_queued {
    require_mutable_merge(mr)
  }
  guard actor.id == mr.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a team administrator may edit this merge request",
    )
  }
}

///|
// Call under the repository write lock. Target and metadata changes commit as
// one revision; API/MCP writes never grant check execution permission.
pub async fn update_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  title : String,
  description : String,
  target : String,
  expected : @ids.MergeEditVersion,
  authorize_checks~ : Bool = false,
) -> Unit {
  let current = require_merge_request(pool, scope, mr.number)
  require_merge_editor(pool, scope, actor, current, expected)
  if target == current.target {
    if title != current.title || description != current.description {
      pool.with_client(client => {
        client.with_transaction(tx => {
          write_merge_request_edit(
            tx,
            scope,
            actor,
            current,
            Modify(Edit(title, description)),
          )
        })
      })
    }
    return
  }
  guard current.status == "open" else {
    raise @domain.BadRequest(
      message="only open merge requests can change target branch",
    )
  }
  let title = title.trim().to_owned()
  guard !title.is_empty() &&
    title.length() <= 200 &&
    description.length() <= 20000 else {
    raise @domain.BadRequest(message="invalid title or description length")
  }
  guard !@gitops.is_merge_queue_branch(target) else {
    raise @domain.BadRequest(
      message="merge queue branches cannot be used in pull requests",
    )
  }
  let comparison = @gitops.compare_branches(git_dir, current.source, target)
  guard comparison.source_sha != comparison.base_sha else {
    raise @domain.BadRequest(message="source branch has no new commits")
  }
  let previous = merge_revision(pool, current)
  let (tree, reason) = (@gitops.merged_tree(git_dir, comparison), "") catch {
    @domain.BadRequest(message~) | @gitops.Failure(message~) => ("", message)
    err => raise err
  }
  let version = current.version + 1L
  let revision = {
    ..comparison,
    version,
    merge_tree: tree,
    block_reason: reason,
  }
  pin_merge_revision(git_dir, current, revision)
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard @store.conflicting_merge(
          tx,
          scope.id,
          current.source,
          target,
          current.id,
        )
        is None else {
        raise @domain.BadRequest(
          message="another open merge request already uses these branches",
        )
      }
      let changed = @store.retarget(
        tx,
        target,
        title,
        description,
        version,
        previous.source_sha != comparison.source_sha,
        current.id,
        expected,
        current.version,
      )
      guard changed == 1 else {
        raise @domain.StaleVersion(
          message="merge request changed; reload before saving",
        )
      }
      insert_merge_revision(tx, current, revision)
      finish_comparison(tx, current, "current")
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(current.id),
        description,
      )
      merge_activity(
        tx,
        { ..current, target, version, },
        Some(actor.id),
        "retargeted",
        body="Changed target branch from `\{current.target}` to `\{target}`.",
      )
    })
  })
  let updated = require_merge_request(pool, scope, current.number)
  if authorize_checks {
    prepare_merge_checks(pool, scope, updated, actor~)
  } else {
    prepare_merge_checks(pool, scope, updated)
  }
}

///|
pub(all) enum MergeEdit {
  Edit(String, String)
  Close
  Draft
}

///|
priv enum MergeWrite {
  Modify(MergeEdit)
  Activate(MergeActivation)
}

///|
pub(all) enum MergeActivation {
  MarkReady
  Reopen
}

///|
pub async fn edit_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  action : MergeEdit,
  expected? : @ids.MergeEditVersion,
) -> Unit {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let expected = expected.unwrap_or(mr.edit_version)
  let mr = require_merge_request(pool, scope, mr.number)
  let queue_entry : Int64? = if action is (Close | Draft) &&
    mr.job_status == "pending" {
    pool.with_client(client => @store.queued(client, mr.id).map(row => row.id))
  } else {
    None
  }
  require_merge_editor(
    pool,
    scope,
    actor,
    mr,
    expected,
    closing_queued=queue_entry is Some(_),
  )
  pool.with_client(client => {
    client.with_transaction(tx => {
      if queue_entry is Some(entry) {
        withdraw_queue_entry(
          tx,
          mr,
          entry,
          actor.id,
          "Removed from the merge queue.",
          dequeued=true,
        )
      }
      write_merge_request_edit(tx, scope, actor, mr, Modify(action))
    })
  })
}

///|
// Call under the repository write lock. Validate and pin the comparison before
// changing status, then commit the state change and its revision together.
pub async fn activate_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected : @ids.MergeEditVersion,
  activation : MergeActivation,
) -> MergeRequest {
  require_merge_editor(pool, scope, actor, mr, expected)
  let comparison = @gitops.compare_branches(git_dir, mr.source, mr.target)
  let previous = if mr.version > 0L {
    Some(merge_revision(pool, mr))
  } else {
    None
  }
  let revision = match previous {
    Some(value) if value.source_sha == comparison.source_sha &&
      value.target_sha == comparison.target_sha &&
      value.target_branch == comparison.target_branch => None
    _ => Some(prepare_merge_revision(git_dir, mr, comparison))
  }
  require_merge_editor(pool, scope, actor, mr, expected)
  pool.with_client(client => {
    client.with_transaction(tx => {
      write_merge_request_edit(tx, scope, actor, mr, Activate(activation))
      if revision is Some(revision) {
        record_merge_revision(
          tx,
          mr,
          revision,
          previous is Some(previous) &&
          previous.source_sha != comparison.source_sha,
        )
      }
      finish_comparison(tx, mr, "current")
    })
  })
  require_merge_request(pool, scope, mr.number)
}

///|
async fn write_merge_request_edit(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  action : MergeWrite,
) -> Unit {
  match action {
    Modify(Edit(title, description)) => {
      let title = title.trim().to_owned()
      guard !title.is_empty() &&
        title.length() <= 200 &&
        description.length() <= 20000 else {
        raise @domain.BadRequest(message="invalid title or description length")
      }
      let _ = @store.edit_merge(tx, title, description, mr.id)
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(mr.id),
        description,
      )
    }
    Modify(Draft) | Activate(MarkReady) => {
      guard mr.status == "open" && mr.draft == (action is Activate(MarkReady)) else {
        raise @domain.BadRequest(
          message="merge request is not in the expected draft state",
        )
      }
      let _ = @store.set_draft(tx, action is Modify(Draft), mr.id)
    }
    Modify(Close) | Activate(Reopen) => {
      guard mr.status ==
        (if action is Modify(Close) { "open" } else { "closed" }) else {
        raise @domain.BadRequest(
          message="merge request is not in the expected open or closed state",
        )
      }
      if action is Activate(Reopen) {
        guard @store.reopen_conflict(tx, scope.id, mr.source, mr.target, mr.id)
          is None else {
          raise @domain.BadRequest(
            message="another open merge request already uses these branches",
          )
        }
      }
      let _ = @store.set_merge_status(
        tx,
        if action is Modify(Close) {
          "closed"
        } else {
          "open"
        },
        mr.id,
      )
    }
  }
  let _ = @store.advance_edit(tx, mr.id)
  if !(action is Modify(Edit(_, _))) {
    let _ = @store.clear_reviews(tx, mr.id)
    ignore(@store.advance_checks(tx, mr.id))
  }
  if action is Activate(Reopen) {
    ignore(@store.request_review_event(tx, mr.id))
  }
  merge_activity(
    tx,
    mr,
    Some(actor.id),
    match action {
      Modify(Edit(_, _)) => "edit"
      Modify(Close) => "close"
      Modify(Draft) => "draft"
      Activate(MarkReady) => "ready"
      Activate(Reopen) => "reopen"
    },
  )
}

///|
pub(all) enum MergeReview {
  Approve(String)
  RequestChanges(String)
  Withdraw(String)
  Comment(String)
}

///|
pub async fn submit_merge_review(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  version : Int64,
  review : MergeReview,
) -> Unit {
  let (decision, body) = match review {
    Approve(text) => ("approved", text)
    RequestChanges(text) => ("changes_requested", text)
    Withdraw(text) => ("withdrawn", text)
    Comment(text) => ("comment", text)
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let allowed = @store.review_access(tx, mr.repository_id, actor.id)
        is Some(_)
      guard allowed else {
        raise @domain.Forbidden(
          message="repository contributor access required",
        )
      }
      let mr = @store.lock_merge(tx, mr.repository_id, mr.id)
      guard body.length() <= 20000 else {
        raise @domain.BadRequest(message="comment is too long")
      }
      guard version == mr.version else {
        raise @domain.StaleVersion(
          message="the branches changed; reload and review the current version",
        )
      }
      if review is Comment(_) {
        guard !body.trim().is_empty() else {
          raise @domain.BadRequest(message="comment cannot be empty")
        }
      } else {
        require_mutable_merge(mr)
        guard mr.status == "open" && !mr.draft else {
          raise @domain.BadRequest(
            message="only open, ready merge requests can be reviewed",
          )
        }
        guard actor.id != mr.author_id ||
          (
            review is Approve(_) &&
            @store.allow_self(tx, mr.repository_id, mr.target) is Some(_)
          ) else {
          raise @domain.Forbidden(
            message="authors may only approve when self approval is enabled for the target branch",
          )
        }
        let _ = @store.submit_review(tx, mr.id, actor.id, version, decision)
      }
      merge_activity(tx, mr, Some(actor.id), decision, body~)
    })
  })
}

///|
pub async fn merge_review_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> (Int64, Int64) {
  pool.with_client(client => {
    let rows = @store.decisions(
      client,
      scope.team_id,
      mr.id,
      mr.version,
      mr.author_id,
      mr.repository_id,
      mr.target,
    )
    let mut approved = 0L
    let mut blocked = 0L
    for row in rows {
      let decision : String = row.decision
      if decision == "approved" {
        approved += 1L
      }
      if decision == "changes_requested" {
        blocked += 1L
      }
    }
    (approved, blocked)
  })
}

///|
// Only the target branch's current protection policy can permit author approval.
pub async fn merge_self_approval_allowed(
  pool : @database.Database,
  mr : MergeRequest,
) -> Bool {
  pool.with_client(client => {
    @store.self_allowed(client, mr.repository_id, mr.target) is Some(_)
  })
}

///|
pub async fn required_merge_approvals(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  branch : String,
) -> Int64 {
  pool.with_client(client => {
    if @store.approvals(client, scope.id, branch) is Some(row) {
      row.required_approvals
    } else {
      0L
    }
  })
}

///|
pub async fn merge_blocker(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  revision : MergeRevision,
) -> String {
  match merge_readiness(pool, scope, mr, Some(revision)) {
    Ready => ""
    Waiting(message~, ..) | Blocked(message~, ..) => message
  }
}

///|
/// Report the background comparison state alongside the saved revision.
pub fn merge_comparison_status(mr : MergeRequest) -> String {
  if mr.status != "open" {
    "current"
  } else if mr.comparison_requested != mr.comparison_processed {
    "pending"
  } else {
    mr.comparison_state
  }
}

///|
/// Called under the repository write lock before a version-bound decision.
pub async fn require_current_merge_comparison(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
  expected : Int64,
) -> Unit {
  guard mr.version > 0L && expected == mr.version else {
    raise @domain.StaleVersion(
      message="the branches changed; reload and review the current version",
    )
  }
  if mr.status != "open" {
    return
  }
  let revision = merge_revision(pool, mr)
  let heads = @gitops.branch_shas(git_dir, [mr.source, mr.target])
  let source = heads.get(mr.source)
  let target = heads.get(mr.target)
  guard source == Some(revision.source_sha) &&
    target == Some(revision.target_sha) &&
    revision.target_branch == mr.target else {
    pool.with_client(client => ignore(@store.request_comparison(client, mr.id)))
    if source is None || target is None {
      let branch = if source is None { mr.source } else { mr.target }
      raise @domain.BadRequest(
        message="branch '\{branch}' is missing or has no commits",
      )
    }
    raise @domain.StaleVersion(
      message="the branches changed; reload and review the current version",
    )
  }
}

///|
async fn merge_readiness(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  revision : MergeRevision?,
) -> MergeReadiness {
  if mr.status != "open" {
    return Blocked(
      code="mr_" + mr.status,
      message="Merge request is \{mr.status}.",
    )
  }
  if mr.draft {
    return Blocked(code="draft", message="Draft: mark ready before merging.")
  }
  match merge_comparison_status(mr) {
    "pending" =>
      return Waiting(
        code="comparison_pending",
        message="Updating branch comparison.",
      )
    "branches_unavailable" =>
      return Blocked(
        code="comparison_unavailable",
        message="Branches are unavailable.",
      )
    "comparison_unavailable" =>
      return Blocked(
        code="comparison_unavailable",
        message="Cannot compare the current branches.",
      )
    _ => ()
  }
  guard revision is Some(revision) else {
    return Waiting(
      code="comparison_pending",
      message="Waiting for the branch comparison.",
    )
  }
  if !revision.block_reason.is_empty() {
    return Blocked(code="comparison_blocked", message=revision.block_reason)
  }
  let (approved, blocked) = merge_review_counts(pool, scope, mr)
  if blocked > 0L {
    return Blocked(
      code="changes_requested",
      message="Changes have been requested for this version.",
    )
  }
  let required = required_merge_approvals(pool, scope, mr.target)
  if approved < required {
    let reason = if merge_self_approval_allowed(pool, mr) {
      "Waiting for \{required} approval. Author approval is allowed."
    } else {
      "Waiting for \{required} approval from another team member."
    }
    return Blocked(code="review_required", message=reason)
  }
  merge_checks_readiness(pool, scope, mr)
}

///|
pub async fn enqueue_merge(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  version : Int64,
  edit_version~ : @ids.MergeEditVersion? = None,
  jump_queue~ : Bool = false,
  authorize_queue_checks~ : Bool = false,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let mr = require_merge_request(pool, scope, mr.number)
  require_mutable_merge(mr)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="team owner or admin required to merge")
  }
  guard version == mr.version else {
    raise @domain.StaleVersion(
      message="branches changed; review the current version before merging",
    )
  }
  // Description changes do not create a code revision. Bind issue-closing
  // side effects to metadata the merger explicitly observed, including clients
  // that inspected an MR before its first closing directive was added.
  if edit_version is Some(expected) {
    guard expected == mr.edit_version else {
      raise @domain.StaleVersion(
        message="merge request metadata changed; reload closing_issue_numbers and edit_version before merging",
      )
    }
  } else if !closing_issue_numbers(mr.description).is_empty() {
    raise @domain.BadRequest(
      message="edit_version is required to confirm closing_issue_numbers before merging",
    )
  }
  let revision = merge_revision(pool, mr)
  let blocked = merge_blocker(pool, scope, mr, revision)
  guard blocked.is_empty() else { raise @domain.BadRequest(message=blocked) }
  if merge_queue_policy(pool, scope.id, mr.target) is Some(_) {
    prepare_merge_checks(
      pool,
      scope,
      mr,
      actor?=if authorize_queue_checks { Some(actor) } else { None },
    )
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let queued = @store.queue_enabled(tx, scope.id, mr.target) is Some(_)
      guard !jump_queue || queued else {
        raise @domain.BadRequest(
          message="the target branch does not have a merge queue",
        )
      }
      let changed = @store.enqueue_job(tx, mr.id, actor.id, mr.version)
      guard changed == 1 else {
        raise @domain.BadRequest(message="a merge is already in progress")
      }
      if queued {
        guard queue_execution_approved(
          tx.reader(),
          scope.team_id,
          mr,
          revision.source_sha,
        ) else {
          raise @domain.Forbidden(
            message="Approve checks for the current source before adding this pull request to the merge queue.",
          )
        }
        let priority : Int64 = if jump_queue {
          let previous : Int64 = @store.priority(tx, scope.id, mr.target)
          invalidate_queue_groups(tx, scope.id, mr.target)
          previous - 1L
        } else {
          0L
        }
        ignore(@store.enqueue_merge(tx, mr.id, priority))
      }
      merge_activity(tx, mr, Some(actor.id), "merge_queued")
    })
  })
}
