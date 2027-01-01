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
  let previous = if mr.head_sha is Some(_) {
    Some(current_comparison(mr))
  } else {
    None
  }
  if previous is Some(previous) {
    if previous.source_sha == comparison.source_sha &&
      previous.target_sha == comparison.target_sha &&
      previous.target_branch == mr.target {
      // Bind a pending reopen to the first observed source, even when its
      // refs are unchanged. A later push must become synchronize independently
      // of when the Pipeline worker next discovers workflows.
      @repository.recover_publication_locked(pool, scope, git_dir)
      pool.with_transaction(tx => finish_comparison(tx, mr, "current"))
      return require_merge_request(pool, scope, mr.number)
    }
  }
  let revision = calculate_comparison(git_dir, comparison)
  with_comparison_change(pool, scope, git_dir, mr, Some(revision), (tx, _) => {
    publish_comparison_state(tx, mr, revision, previous)
    finish_comparison(tx, mr, "current")
  })
  require_merge_request(pool, scope, mr.number)
}

///|
async fn publish_comparison_state(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  revision : MergeRevision,
  previous : MergeRevision?,
) -> Unit {
  let source_changed = previous is Some(old) &&
    old.source_sha != revision.source_sha
  let same_range = previous is Some(old) &&
    !source_changed &&
    old.target_branch == revision.target_branch &&
    old.base_sha == revision.base_sha
  let range_activity_id = if same_range {
    mr.range_activity_id
  } else {
    @store.reserve_range_activity(tx)
  }
  save_comparison(tx, mr, revision)
  ignore(
    @store.record_comparison_event(tx, range_activity_id, source_changed, mr.id),
  )
  if same_range {
    return
  }
  merge_activity(
    tx,
    { ..mr, range_activity_id, },
    if mr.head_sha is None {
      Some(mr.author_id)
    } else {
      None
    },
    if mr.head_sha is None {
      "opened"
    } else {
      "updated"
    },
  )
}

///|
async fn with_comparison_change(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  mr : MergeRequest,
  revision : MergeRevision?,
  remove_candidate~ : Bool = false,
  actor? : @domain.CurrentUser,
  write : async (@database.DbTransaction, MergeRequest) -> Unit,
) -> Unit {
  async fn apply_change(tx : @database.DbTransaction) -> Unit {
    if actor is Some(user) {
      ignore(
        @repository.repository_scope_tx(tx, user, scope.repo, operation=Write),
      )
      guard user.id == mr.author_id ||
        @identity.can_manage_team_tx(tx, user, scope.team_id) else {
        raise @domain.Forbidden(
          message="only the author or a team administrator may edit this merge request",
        )
      }
    }
    let live = @store.lock_merge(tx, scope.id, mr.id)
    guard live.repository_id == scope.id &&
      same_review_range(mr, live) &&
      mr.target_sha == live.target_sha &&
      mr.edit_version == live.edit_version &&
      mr.job_status == live.job_status &&
      mr.status == live.status else {
      raise @domain.StaleVersion(
        message="merge request changed; reload before saving",
      )
    }
    write(tx, live)
  }
  if revision is None && !remove_candidate {
    if actor is Some(_) {
      @repository.recover_publication_locked(pool, scope, dir)
    }
    pool.with_transaction(apply_change)
    return
  }
  let retain_range = revision is Some(r) &&
    (
      mr.head_sha != Some(r.source_sha) ||
      mr.merge_base_sha != Some(r.base_sha) ||
      mr.target != r.target_branch
    )
  @repository.with_pull_publication(
    pool,
    scope,
    dir,
    mr.number,
    mr.source,
    revision,
    initial=mr.head_sha is None && revision is Some(_),
    retain_range~,
    verify_source_head=mr.source_repository_id is None,
    apply_change,
  )
}

///|
async fn calculate_comparison(
  git_dir : String,
  comparison : @gitops.Revision,
) -> MergeRevision {
  let (tree, reason) = (@gitops.merged_tree(git_dir, comparison), "") catch {
    @domain.BadRequest(message~) | @gitops.Failure(message~) => ("", message)
    err => raise err
  }
  {
    ..comparison,
    range_activity_id: 0L,
    merge_tree: tree,
    review_diff_hash: @gitops.review_diff_hash(git_dir, comparison),
    review_patch_id: @gitops.review_patch_id(git_dir, comparison),
    block_reason: reason,
  }
}

///|
async fn save_comparison(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  revision : MergeRevision,
) -> Unit {
  ignore(
    @store.save_comparison(
      tx,
      mr.id,
      revision.source_sha,
      revision.target_sha,
      revision.base_sha,
      revision.merge_tree,
      revision.block_reason,
      revision.review_diff_hash,
      revision.review_patch_id,
    ),
  )
}

///|
async fn carry_forward_approvals(
  tx : @database.DbTransaction,
  mr : MergeRequest,
) -> Unit {
  let carried = @store.carry_forward_equivalent_approvals(tx, mr.id)
  if carried.is_empty() {
    return
  }
  let live = @store.lock_merge(tx, mr.repository_id, mr.id)
  for item in carried {
    merge_activity(
      tx,
      live,
      Some(item.user_id),
      "approval_carried_forward",
      body="Carried forward approval from equivalent commit `\{item.from_commit_sha}`.",
    )
  }
}

///|
async fn validate_merge_assignee(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  assignee : @domain.UserId?,
) -> Unit {
  if assignee is Some(id) {
    guard @store.eligible_assignee(tx, scope.id, id) is Some(_) else {
      raise @domain.BadRequest(
        message="assignee must be a repository contributor",
      )
    }
  }
}

///|
pub async fn merge_assignee_candidates(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
) -> Array[IssueAssignee] {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Read)
  @store.assignees(pool, scope.id).map(row => {
    id: row.id,
    display_name: row.display_name,
    name_key: row.name_key,
  })
}

///|
pub async fn set_merge_assignee(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  assignee : @domain.UserId?,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let current = require_merge_request(pool, scope, mr.number)
  require_mutable_merge(current)
  guard actor.id == current.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a team administrator may edit this merge request",
    )
  }
  if assignee == current.assignee_id {
    return
  }
  pool.with_transaction(tx => {
    validate_merge_assignee(tx, scope, assignee)
    let live = @store.lock_merge(tx, scope.id, current.id)
    require_mutable_merge(live)
    ignore(@store.set_merge_assignee(tx, assignee, live.id))
    merge_activity(tx, live, Some(actor.id), "assigned")
  })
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
  assignee? : @domain.UserId,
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
  let revision = calculate_comparison(git_dir, comparison)
  let number = @store.proposed_number(pool, scope.id)
  @repository.with_pull_publication(
    pool,
    scope,
    git_dir,
    number,
    source,
    Some(revision),
    initial=true,
    tx => {
      ignore(
        @repository.repository_scope_tx(tx, actor, scope.repo, operation=Write),
      )
      guard @store.existing_merge(tx, scope.id, source, target) is None else {
        raise @domain.BadRequest(
          message="an open merge request already exists for these branches",
        )
      }
      validate_merge_assignee(tx, scope, assignee)
      let row = @store.next_merge(tx, scope.id)
      guard row.number == number else {
        raise @domain.StaleVersion(message="merge request number changed")
      }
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
        assignee_id=assignee,
      )
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(id),
        description,
      )
      let mr = @store.lock_merge(tx, scope.id, id)
      publish_comparison_state(tx, mr, revision, None)
      finish_comparison(tx, mr, "current")
    },
  )
  let created = require_merge_request(pool, scope, number)
  if authorize_checks {
    prepare_merge_checks(pool, scope, git_dir, created, actor~)
  } else {
    prepare_merge_checks(pool, scope, git_dir, created)
  }
  created
}

///|
pub async fn create_fork_merge_request(
  pool : @database.Database,
  root : String,
  target_scope : @repository.RepositoryScope,
  source_scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  title : String,
  description : String,
  source : String,
  target : String,
  draft : Bool,
) -> MergeRequest {
  @repository.require_repository_read(pool, Some(actor), target_scope)
  @repository.authorize_repository(
    pool,
    actor,
    source_scope.repo,
    @repository.Write,
  )
  guard source_scope.id != target_scope.id else {
    raise @domain.BadRequest(
      message="fork pull requests require a fork repository distinct from the target repository",
    )
  }
  guard @repository.fork_source_repository_id(pool, source_scope.id) ==
    Some(target_scope.id) else {
    raise @domain.BadRequest(
      message="source repository is not a fork of the target repository",
    )
  }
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
  let (source_lock, fork_git_dir) = @repository.open_repository_read(
    pool,
    root,
    Some(actor),
    source_scope,
  )
  defer source_lock.close()
  let target_lock = @repository.repository_write_lock(root, target_scope.repo)
  defer target_lock.close()
  let target_git_dir = @repository.resolve_repository_dir(
    root,
    target_scope.repo,
  )
  let source_sha = @gitops.fetch_fork_branch(
    target_git_dir, fork_git_dir, source,
  )
  let target_sha = @gitops.branch_sha(target_git_dir, target)
  let comparison = @gitops.compare_commits(
    target_git_dir, source_sha, target_sha, target,
  )
  guard comparison.source_sha != comparison.base_sha else {
    raise @domain.BadRequest(message="source branch has no new commits")
  }
  let revision = calculate_comparison(target_git_dir, comparison)
  let number = @store.proposed_number(pool, target_scope.id)
  @repository.with_pull_publication(
    pool,
    target_scope,
    target_git_dir,
    number,
    source,
    Some(revision),
    initial=true,
    verify_source_head=false,
    tx => {
      guard @store.existing_merge(
          tx,
          target_scope.id,
          source,
          target,
          source_repository_id=Some(source_scope.id),
        )
        is None else {
        raise @domain.BadRequest(
          message="an open merge request already exists for these branches",
        )
      }
      let row = @store.next_merge(tx, target_scope.id)
      guard row.number == number else {
        raise @domain.StaleVersion(message="merge request number changed")
      }
      let id : Int64 = @store.insert_merge(
        tx,
        target_scope.id,
        number,
        actor.id,
        title,
        description,
        source,
        target,
        draft,
        None,
        source_repository_id=Some(source_scope.id),
      )
      @attachments.replace_references(
        tx,
        target_scope.id,
        actor.id,
        MergeRequest(id),
        description,
      )
      let mr = @store.lock_merge(tx, target_scope.id, id)
      publish_comparison_state(tx, mr, revision, None)
      finish_comparison(tx, mr, "current")
    },
  )
  let created = require_merge_request(pool, target_scope, number)
  prepare_merge_checks(pool, target_scope, target_git_dir, created)
  created
}

///|
pub async fn refresh_fork_merge_request(
  pool : @database.Database,
  root : String,
  target_scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> MergeRequest {
  guard mr.source_repository_id is Some(source_repo_id) else {
    let target_lock = @repository.repository_write_lock(root, target_scope.repo)
    defer target_lock.close()
    let target_git_dir = @repository.resolve_repository_dir(
      root,
      target_scope.repo,
    )
    return refresh_merge_request(pool, target_scope, target_git_dir, mr)
  }
  if mr.status != "open" ||
    mr.job_status == "pending" ||
    mr.job_status == "running" {
    return mr
  }
  guard @repository.repository_repo_id(pool, source_repo_id) is Some(fork_repo) else {
    raise @domain.NotFound(message="fork repository no longer exists")
  }
  let fork_lock = @repository.repository_read_lock(root, fork_repo)
  defer fork_lock.close()
  let fork_git_dir = @repository.resolve_repository_dir(root, fork_repo)
  let target_lock = @repository.repository_write_lock(root, target_scope.repo)
  defer target_lock.close()
  let target_git_dir = @repository.resolve_repository_dir(
    root,
    target_scope.repo,
  )
  let source_sha = @gitops.fetch_fork_branch(
    target_git_dir,
    fork_git_dir,
    mr.source,
  )
  let target_sha = @gitops.branch_sha(target_git_dir, mr.target)
  let comparison = @gitops.compare_commits(
    target_git_dir,
    source_sha,
    target_sha,
    mr.target,
  )
  let previous = if mr.head_sha is Some(_) {
    Some(current_comparison(mr))
  } else {
    None
  }
  if previous is Some(previous) &&
    previous.source_sha == comparison.source_sha &&
    previous.target_sha == comparison.target_sha &&
    previous.target_branch == mr.target {
    @repository.recover_publication_locked(pool, target_scope, target_git_dir)
    pool.with_transaction(tx => finish_comparison(tx, mr, "current"))
    return require_merge_request(pool, target_scope, mr.number)
  }
  let revision = calculate_comparison(target_git_dir, comparison)
  with_comparison_change(
    pool,
    target_scope,
    target_git_dir,
    mr,
    Some(revision),
    (tx, _) => {
      publish_comparison_state(tx, mr, revision, previous)
      finish_comparison(tx, mr, "current")
    },
  )
  let updated = require_merge_request(pool, target_scope, mr.number)
  prepare_merge_checks(pool, target_scope, target_git_dir, updated)
  updated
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
  observed? : ObservedRetarget,
  assignee? : @core.Patch[@domain.UserId],
) -> Unit {
  let current = require_merge_request(pool, scope, mr.number)
  require_merge_editor(pool, scope, actor, current, expected)
  let next_assignee = assignee
    .map(patch => patch.apply(current.assignee_id))
    .unwrap_or(current.assignee_id)
  let assignee_changed = next_assignee != current.assignee_id
  if observed is Some(original) {
    original.range.validate(
      current,
      edit_version=expected,
      target_sha=original.target_sha,
    )
  }
  if target == current.target {
    if title != current.title ||
      description != current.description ||
      assignee_changed {
      pool.with_transaction(tx => {
        if assignee_changed {
          validate_merge_assignee(tx, scope, next_assignee)
        }
        write_merge_request_edit(
          tx,
          scope,
          actor,
          current,
          Modify(Edit(title, description)),
          assignee_id=next_assignee,
          update_assignee=assignee_changed,
        )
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
  if observed is Some(_) {
    verify_observed_refs(pool, git_dir, current)
  }
  let comparison = @gitops.compare_branches(git_dir, current.source, target)
  if observed is Some(original) &&
    comparison.source_sha != original.range.head_sha {
    raise ObservationConflict(
      field=Head,
      message="The pull request head changed. Refresh before retrying.",
    )
  }
  guard comparison.source_sha != comparison.base_sha else {
    raise @domain.BadRequest(message="source branch has no new commits")
  }
  let previous = current_comparison(current)
  let revision = calculate_comparison(git_dir, comparison)
  let mut updated = current
  with_comparison_change(
    pool,
    scope,
    git_dir,
    current,
    Some(revision),
    actor~,
    (tx, live) => {
      // A push and revert can change the generation without changing either tip.
      if observed is Some(original) {
        original.range.validate(
          live,
          edit_version=expected,
          target_sha=original.target_sha,
        )
      }
      let range_activity_id = @store.reserve_range_activity(tx)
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
      if assignee_changed {
        validate_merge_assignee(tx, scope, next_assignee)
      }
      let changed = @store.retarget(
        tx,
        target,
        title,
        description,
        range_activity_id,
        previous.source_sha != comparison.source_sha,
        current.id,
        expected,
        current.head_sha,
        assignee_id=next_assignee,
        update_assignee=assignee_changed,
      )
      guard changed == 1 else {
        raise @domain.StaleVersion(
          message="merge request changed; reload before saving",
        )
      }
      save_comparison(tx, current, revision)
      carry_forward_approvals(tx, current)
      ignore(
        @store.dismiss_approvals(
          tx,
          current.id,
          "target branch changed",
          only_stale=true,
        ),
      )
      finish_comparison(tx, current, "current")
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(current.id),
        description,
      )
      updated = @store.lock_merge(tx, scope.id, live.id)
      merge_activity(
        tx,
        updated,
        Some(actor.id),
        "retargeted",
        body="Changed target branch from `\{current.target}` to `\{target}`.",
      )
    },
  )
  prepare_merge_checks(
    pool,
    scope,
    git_dir,
    updated,
    actor?=observed.map(_ => actor),
  )
}

///|
pub(all) enum MergeEdit {
  Edit(String, String)
  Close(String)
  Draft(String)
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
  let queue_entry : Int64? = if action is (Close(_) | Draft(_)) &&
    mr.job_status == "pending" {
    @store.queued(pool, mr.id).map(row => row.id)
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
  async fn change(tx : @database.DbTransaction) -> Unit {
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
  }
  match action {
    Close(dir) | Draft(dir) =>
      with_comparison_change(
        pool,
        scope,
        dir,
        mr,
        None,
        actor~,
        remove_candidate=true,
        (tx, _) => change(tx),
      )
    Edit(_, _) => pool.with_transaction(change)
  }
}

///|
// Call under the repository write lock. The status, remap scheduling
// and comparison share the same publication decision.
pub async fn activate_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected : @ids.MergeEditVersion,
  activation : MergeActivation,
) -> MergeRequest {
  apply_merge_activation(
    pool,
    scope,
    git_dir,
    actor,
    mr,
    expected,
    activation,
    None,
  ).0
}

///|
// Call under the repository write lock. Reopening may discover new work,
// but the editor can only authorize checks for the comparison they saw.
pub async fn activate_merge_request_with_checks(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected : @ids.MergeEditVersion,
  activation : MergeActivation,
  observed : ObservedReviewRange?,
  target_sha? : String,
) -> Unit {
  guard activation is Reopen || observed is Some(_) else {
    raise @domain.BadRequest(message="A review comparison is required.")
  }
  let (updated, check_actor) = apply_merge_activation(
    pool,
    scope,
    git_dir,
    actor,
    mr,
    expected,
    activation,
    observed,
    target_sha?,
  )
  prepare_merge_checks(pool, scope, git_dir, updated, actor?=check_actor)
}

///|
async fn apply_merge_activation(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected : @ids.MergeEditVersion,
  activation : MergeActivation,
  observed : ObservedReviewRange?,
  target_sha? : String,
) -> (MergeRequest, @domain.CurrentUser?) {
  require_merge_editor(pool, scope, actor, mr, expected)
  let previous = if mr.head_sha is Some(_) {
    Some(current_comparison(mr))
  } else {
    None
  }
  let revision = if activation is MarkReady && observed is Some(range) {
    range.validate(mr, target_sha?)
    verify_observed_refs(pool, git_dir, mr)
    None
  } else {
    let comparison = @gitops.compare_branches(git_dir, mr.source, mr.target)
    match previous {
      Some(value) if value.source_sha == comparison.source_sha &&
        value.target_sha == comparison.target_sha &&
        value.target_branch == comparison.target_branch => None
      _ => Some(calculate_comparison(git_dir, comparison))
    }
  }
  require_merge_editor(pool, scope, actor, mr, expected)
  let mut check_actor = None
  let mut updated = mr
  with_comparison_change(pool, scope, git_dir, mr, revision, actor~, (tx, live) => {
    // Check the locked generation before the transition advances it. Even a
    // round trip back to the same head invalidates the old authorization.
    if observed is Some(range) && revision is None {
      check_actor = try {
        range.validate(live, target_sha?)
        Some(actor)
      } catch {
        ObservationConflict(..) | @domain.BadRequest(_) if activation is Reopen =>
          None
        err => raise err
      }
    }
    write_merge_request_edit(tx, scope, actor, live, Activate(activation))
    if revision is Some(revision) {
      publish_comparison_state(tx, live, revision, previous)
    }
    finish_comparison(tx, live, "current")
    // The lifecycle trigger reads the latest comparison when the activity is inserted.
    updated = @store.lock_merge(tx, scope.id, live.id)
    merge_activity(
      tx,
      updated,
      Some(actor.id),
      if activation is MarkReady {
        "ready"
      } else {
        "reopen"
      },
    )
  })
  (updated, check_actor)
}

///|
async fn write_merge_request_edit(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  action : MergeWrite,
  assignee_id~ : @domain.UserId? = None,
  update_assignee~ : Bool = false,
) -> Unit {
  match action {
    Modify(Edit(title, description)) => {
      let title = title.trim().to_owned()
      guard !title.is_empty() &&
        title.length() <= 200 &&
        description.length() <= 20000 else {
        raise @domain.BadRequest(message="invalid title or description length")
      }
      let _ = @store.edit_merge(
        tx,
        title,
        description,
        mr.id,
        assignee_id~,
        update_assignee~,
      )
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(mr.id),
        description,
      )
    }
    Modify(Draft(_)) | Activate(MarkReady) => {
      guard mr.status == "open" && mr.draft == (action is Activate(MarkReady)) else {
        raise @domain.BadRequest(
          message="merge request is not in the expected draft state",
        )
      }
      let _ = @store.set_draft(tx, action is Modify(Draft(_)), mr.id)
    }
    Modify(Close(_)) | Activate(Reopen) => {
      guard mr.status ==
        (if action is Modify(Close(_)) { "open" } else { "closed" }) else {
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
        if action is Modify(Close(_)) {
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
    let _ = @store.dismiss_approvals(tx, mr.id, "pull request state changed")
    ignore(@store.advance_checks(tx, mr.id))
  }
  match action {
    // Mark the first comparison as reopened before publishing any changed refs.
    Activate(Reopen) => ignore(@store.request_review_event(tx, mr.id))
    Activate(MarkReady) => ()
    Modify(edit) =>
      merge_activity(
        tx,
        mr,
        Some(actor.id),
        match edit {
          Edit(_, _) => "edit"
          Close(_) => "close"
          Draft(_) => "draft"
        },
      )
  }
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
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  number : Int64,
  observed : ObservedReviewRange,
  review : MergeReview,
  target_sha? : String,
  write_token? : String,
) -> Unit {
  guard @repository.can_access_repository(pool, actor, scope.repo, Write) else {
    raise @domain.Forbidden(message="repository contributor access required")
  }
  let mr = require_merge_request(pool, scope, number)
  observed.validate(mr, target_sha?)
  verify_observed_refs(pool, git_dir, mr)
  persist_review(pool, actor, mr, Formal(observed, review), write_token?)
}

///|
pub async fn submit_merge_comment(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  body : String,
) -> Unit {
  persist_review(pool, actor, mr, Conversation(body))
}

///|
priv enum ReviewSubmission {
  Conversation(String)
  Formal(ObservedReviewRange, MergeReview)
}

///|
async fn persist_review(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  submission : ReviewSubmission,
  write_token? : String,
) -> Unit {
  let (decision, body) = match submission {
    Formal(_, Approve(text)) => ("approved", text)
    Formal(_, RequestChanges(text)) => ("changes_requested", text)
    Formal(_, Withdraw(text)) => ("withdrawn", text)
    Formal(_, Comment(text)) | Conversation(text) => ("comment", text)
  }
  pool.with_transaction(tx => {
    if write_token is Some(token) {
      let current = @identity.authenticate_access_token_tx(tx, token, "write")
      guard current.id == actor.id else {
        raise @domain.Forbidden(message="reviewer changed")
      }
    }
    guard @store.review_access(tx, mr.repository_id, actor.id) is Some(_) else {
      raise @domain.Forbidden(message="repository contributor access required")
    }
    let verified_tip = mr.target_sha
    let mr = @store.lock_merge(tx, mr.repository_id, mr.id)
    if submission is Formal(range, _) {
      range.validate(mr, target_sha?=verified_tip)
    }
    guard body.length() <= 20000 else {
      raise @domain.BadRequest(message="comment is too long")
    }
    let pending = if submission is Formal(_, _) {
      @store.take_pending_comments(tx, mr.id, actor.id)
    } else {
      []
    }
    if submission is Conversation(_) ||
      (submission is Formal(_, Comment(_)) && pending.is_empty()) {
      guard !body.trim().is_empty() else {
        raise @domain.BadRequest(message="comment cannot be empty")
      }
    } else if !(submission is Formal(_, Comment(_))) {
      require_mutable_merge(mr)
      guard mr.status == "open" && !mr.draft else {
        raise @domain.BadRequest(
          message="only open, ready merge requests can be reviewed",
        )
      }
      guard actor.id != mr.author_id ||
        (
          submission is Formal(_, Approve(_) | Withdraw(_)) &&
          @store.allow_self(tx, mr.repository_id, mr.target) is Some(_)
        ) else {
        raise @domain.Forbidden(
          message="authors may only approve or withdraw their own review when self approval is enabled for the target branch",
        )
      }
    }
    if submission is Formal(_, _) && mr.head_sha is Some(_) {
      guard @store.submit_review(tx, mr.id, actor.id, decision) == 1 else {
        raise ObservationConflict(
          field=Comparison,
          message="Review comparison unavailable.",
        )
      }
    }
    for item in pending {
      let id : Int64 = @store.insert_root(
        tx,
        mr.id,
        actor.id,
        item.body,
        item.version,
      )
      ignore(@store.anchor(tx, item.anchor, id, mr.id))
      if item.anchor.commit_sha.is_empty() &&
        (
          Some(item.anchor.base_sha) != mr.merge_base_sha ||
          Some(item.anchor.head_sha) != mr.head_sha
        ) {
        @store.schedule_historical_anchor(tx, mr.id)
      }
      @attachments.replace_references(
        tx,
        mr.repository_id,
        actor.id,
        MergeComment(id),
        item.body,
      )
    }
    if !(submission is Formal(_, Comment(_)) &&
      body.trim().is_empty() &&
      !pending.is_empty()) {
      merge_activity(tx, mr, Some(actor.id), decision, body~)
    }
    if submission is Formal(_, Comment(_)) {
      ignore(@store.complete_review_request(tx, mr.id, actor.id))
    }
  })
}

///|
pub async fn merge_review_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> (Int64, Int64) {
  let rows = @store.decisions(pool, scope.id, mr.id)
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
}

///|
// Only the target branch's current protection policy can permit author approval.
pub async fn merge_self_approval_allowed(
  pool : @database.Database,
  mr : MergeRequest,
) -> Bool {
  @store.self_allowed(pool, mr.repository_id, mr.target) is Some(_)
}

///|
/// Report whether a merged pull request's source branch is eligible for
/// deletion: still exists at the exact merged head SHA, is not the target or
/// default branch, is not protected, and is not referenced by any open PR.
pub async fn can_delete_merged_source_branch(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : MergeRequest,
) -> Bool {
  guard mr.repository_id == scope.id &&
    mr.status == "merged" &&
    mr.source != mr.target &&
    mr.head_sha is Some(expected_sha) else {
    return false
  }
  let default_branch = @gitops.default_ref(git_dir) catch { _ => "" }
  guard mr.source != default_branch else { return false }
  let tip = @gitops.branch_shas(git_dir, [mr.source]).get(mr.source) catch {
    _ => None
  }
  guard tip == Some(expected_sha) else { return false }
  guard @store.protected_branch(pool, scope.id, mr.source) is None else {
    return false
  }
  @store.open_merge_using_branch(pool, scope.id, mr.source) is None
}

///|
/// Delete a merged pull request's source branch under the repository write
/// lock, verifying authorization, branch protection, open-PR references, and
/// exact merged head SHA before running `git update-ref -d`.
pub async fn delete_merged_source_branch(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected_sha~ : String,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  guard actor.id == mr.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a team administrator may delete the source branch",
    )
  }
  guard mr.status == "merged" else {
    raise @domain.BadRequest(
      message="only merged pull requests can delete their source branch",
    )
  }
  guard mr.source != mr.target else {
    raise @domain.BadRequest(message="cannot delete the target branch")
  }
  guard mr.head_sha is Some(head_sha) && head_sha == expected_sha else {
    raise @domain.StaleVersion(
      message="pull request head SHA changed; reload before deleting the source branch",
    )
  }
  let default_branch = @gitops.default_ref(git_dir) catch { _ => "" }
  guard mr.source != default_branch else {
    raise @domain.Forbidden(message="default branch cannot be deleted")
  }
  pool.with_transaction(tx => {
    let locked = @store.lock_merge(tx, scope.id, mr.id)
    guard locked.status == "merged" && locked.head_sha == Some(head_sha) else {
      raise @domain.StaleVersion(
        message="pull request changed; reload before deleting the source branch",
      )
    }
    guard @store.lock_rule(tx, scope.id, locked.source) is None else {
      raise @domain.Forbidden(message="protected branch cannot be deleted")
    }
    guard @store.open_merge_using_branch_tx(tx, scope.id, locked.source) is None else {
      raise @domain.BadRequest(
        message="source branch is still used by another open pull request",
      )
    }
    let tip = @gitops.branch_shas(git_dir, [locked.source]).get(locked.source)
    guard tip is Some(current_sha) else { return }
    guard current_sha == head_sha else {
      raise @domain.StaleVersion(
        message="source branch has new commits since merge and cannot be deleted from this pull request",
      )
    }
    ignore(
      @gitops.merge_git(git_dir, [
        "update-ref",
        "--no-deref",
        "-d",
        "refs/heads/" + locked.source,
        head_sha,
      ]),
    )
    @repo_db.record_source_push(
      tx,
      [locked.id],
      "pr-source-delete:\{locked.id}:\{head_sha}",
      Some(actor.id),
      None,
      "source_deleted",
      Some(head_sha),
      None,
    )
  })
}

///|
pub async fn required_merge_approvals(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  branch : String,
) -> Int64 {
  if @store.approvals(pool, scope.id, branch) is Some(row) {
    row.required_approvals
  } else {
    0L
  }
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
  if mr.head_sha is None && mr.comparison_state == "current" {
    "pending"
  } else if mr.status != "open" {
    "current"
  } else if mr.comparison_requested != mr.comparison_processed {
    "pending"
  } else {
    mr.comparison_state
  }
}

///|
/// Called under the repository write lock before approving or publishing a comparison.
pub async fn require_current_merge_comparison(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
) -> Unit {
  guard mr.head_sha is Some(_) else {
    raise @domain.StaleVersion(
      message="the branches changed; reload and review the current comparison",
    )
  }
  if mr.status != "open" {
    return
  }
  let revision = current_comparison(mr)
  let (source, target) = if mr.source_repository_id is Some(_) {
    let pull_head = @gitops.read_pull_refs(git_dir, mr.number).head
    let target_heads = @gitops.branch_shas(git_dir, [mr.target])
    (
      if pull_head.is_empty() {
        None
      } else {
        Some(pull_head)
      },
      target_heads.get(mr.target),
    )
  } else {
    let heads = @gitops.branch_shas(git_dir, [mr.source, mr.target])
    (heads.get(mr.source), heads.get(mr.target))
  }
  guard source == Some(revision.source_sha) &&
    target == Some(revision.target_sha) &&
    revision.target_branch == mr.target else {
    ignore(@store.request_comparison(pool, mr.id))
    wake_merge_comparison_worker()
    if source is None || target is None {
      let branch = if source is None { mr.source } else { mr.target }
      raise @domain.BadRequest(
        message="branch '\{branch}' is missing or has no commits",
      )
    }
    raise @domain.StaleVersion(
      message="the branches changed; reload and review the current comparison",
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
      message="Changes have been requested.",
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
  git_dir : String,
  actor : @domain.CurrentUser,
  number : Int64,
  observed : ObservedMerge,
  target_sha? : String,
  merge_token? : String,
  jump_queue~ : Bool = false,
  authorize_queue_checks~ : Bool = false,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="team owner or admin required to merge")
  }
  let mr = require_merge_request(pool, scope, number)
  observed.range.validate(mr, edit_version=observed.edit_version, target_sha?)
  verify_observed_refs(pool, git_dir, mr)
  require_mutable_merge(mr)
  let revision = current_comparison(mr)
  let blocked = merge_blocker(pool, scope, mr, revision)
  guard blocked.is_empty() else { raise @domain.BadRequest(message=blocked) }
  pool.with_transaction(tx => {
    if merge_token is Some(token) {
      let current = @identity.authenticate_access_token_tx(tx, token, "merge")
      guard current.id == actor.id else {
        raise @domain.Forbidden(message="merge operator changed")
      }
    }
    guard @identity.can_manage_team_tx(tx, actor, scope.team_id) else {
      raise @domain.Forbidden(message="team owner or admin required to merge")
    }
    // Lock the branch before the MR, as in branch policy updates. Queue
    // authorization and job insertion must roll back together on conflict.
    let queued = @store.queue_enabled(tx, scope.id, mr.target) is Some(_)
    let mr = @store.lock_merge(tx, scope.id, mr.id)
    observed.range.validate(
      mr,
      edit_version=observed.edit_version,
      target_sha=revision.target_sha,
    )
    require_mutable_merge(mr)
    guard !jump_queue || queued else {
      raise @domain.BadRequest(
        message="the target branch does not have a merge queue",
      )
    }
    let changed = @store.enqueue_job(tx, mr, actor.id)
    guard changed == 1 else {
      raise @domain.BadRequest(message="a merge is already in progress")
    }
    if queued {
      prepare_merge_checks_tx(
        tx,
        scope,
        git_dir,
        mr,
        revision,
        if authorize_queue_checks {
          Some(actor.id)
        } else {
          None
        },
        [],
        false,
      )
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
  wake_merge_worker()
}
