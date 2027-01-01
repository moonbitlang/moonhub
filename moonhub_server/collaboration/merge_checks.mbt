///|
pub struct MergeCheck {
  workflow_path : String
  required : Bool
  state : String
  conclusion : String
  run_number : @ids.RunNumber?
  candidate_sha : String?
  error : String
}

///|
pub async fn required_merge_checks(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  branch : String,
) -> Array[@v1.RequiredCheck] {
  pool.with_read_snapshot(tx => @store.required_results(tx, scope.id, branch))
}

///|
pub async fn merge_checks(
  pool : @database.Database,
  mr : MergeRequest,
) -> Array[MergeCheck] {
  @store.merge_checks(pool, mr).map(row => {
    workflow_path: row.workflow_path,
    required: !(row.automatic : Bool),
    state: row.state,
    conclusion: row.conclusion,
    run_number: row.run_number,
    candidate_sha: row.candidate_sha,
    error: row.last_error,
  })
}

///|
// Call under the repository write lock. An explicit manager approves this exact
// comparison; otherwise only a durable manager push of the source can authorize it.
pub async fn prepare_merge_checks(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : MergeRequest,
  actor? : @domain.CurrentUser,
  workflows~ : Array[String] = [],
  reapprove~ : Bool = false,
) -> Unit {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  if mr.status != "open" || mr.draft || mr.head_sha is None {
    return
  }
  let revision = current_comparison(mr)
  let manager = if actor is Some(actor) &&
    @identity.can_manage_team(pool, actor, scope.team_id) &&
    @repository.can_access_repository(pool, actor, scope.repo, Write) {
    Some(actor.id)
  } else {
    None
  }
  pool.with_transaction(tx => {
    let generation = @store.check_generation(tx, mr.id)
    guard generation == mr.check_generation else { return }
    prepare_merge_checks_tx(
      tx, scope, git_dir, mr, revision, manager, workflows, reapprove,
    )
  })
}

///|
async fn prepare_merge_checks_tx(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : MergeRequest,
  revision : MergeRevision,
  manager : @domain.UserId?,
  workflows : Array[String],
  reapprove : Bool,
) -> Unit {
  let generation = mr.check_generation
  let is_fork = mr.source_repository_id is Some(_)
  let fork_policy = if is_fork {
    @repo_db.fork_pr_check_policy_tx(tx, scope.id)
  } else {
    ""
  }
  // A recorded push may grant fresh permission, but cannot resolve an
  // ambiguous target left by the schema 87 migration.
  let explicit = manager is Some(_)
  let requester = if is_fork {
    match fork_policy {
      "untrusted" => Some(manager.unwrap_or(mr.author_id))
      "approval_required" => manager
      _ => None
    }
  } else if explicit {
    manager
  } else {
    @store.ref_actor(
      tx,
      scope.team_id,
      scope.id,
      mr.source,
      revision.source_sha,
    ).map(row => row.actor_id)
  }
  let approved_by = if is_fork && fork_policy == "disabled" {
    None
  } else if requester is Some(user_id) &&
    @store.approve_execution(
      tx,
      mr.id,
      generation,
      revision.source_sha,
      user_id,
      explicit=explicit || (is_fork && fork_policy == "untrusted"),
    ) ==
    1 {
    requester
  } else if is_fork && fork_policy == "untrusted" {
    Some(manager.unwrap_or(mr.author_id))
  } else {
    // A conflict can mean an inactive grant. Reuse only a valid approval
    // for this target, preferring the requester on a repeated approval.
    @store.approved_execution(
      tx,
      scope.team_id,
      mr.id,
      generation,
      revision.source_sha,
      requester,
    ).map(row => row.requested_by_user_id)
  }
  let paths = @store.required_paths(tx, scope.id, mr.target)
  let required : Array[String] = paths.map(row => row.workflow_path)
  let selected = required.copy()
  for path in workflows {
    if !selected.contains(path) {
      selected.push(path)
    }
  }
  for row in @store.reconcile_check_paths(tx, mr.id, generation) {
    let path : String = row.workflow_path
    if !selected.contains(path) {
      selected.push(path)
    }
  }
  let mut inserted = false
  for path in selected {
    if @store.insert_check(
        tx,
        mr.id,
        generation,
        path,
        !required.contains(path),
      ) ==
      1 {
      inserted = true
    }
    if approved_by is Some(approved_by) {
      let effective_explicit = explicit ||
        (is_fork && fork_policy == "untrusted")
      ignore(
        @store.request_check(
          tx,
          approved_by,
          mr.id,
          generation,
          path,
          effective_explicit,
          reapprove && effective_explicit,
        ),
      )
    }
  }
  // Every new row owns its inputs, even when a conflict prevents creation
  // of a candidate. Pin once per batch before the transaction can commit.
  if inserted {
    @gitops.archive_check(git_dir, mr.number, revision)
  }
}

///|
pub async fn approve_merge_checks(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, Write)
  let observed = mr
  let mr = require_merge_request(pool, scope, mr.number)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="repository owner or admin required to approve checks",
    )
  }
  require_mutable_merge(mr)
  let reload_message = "Reload and approve the current pull request head."
  guard same_review_range(observed, mr) &&
    observed.check_generation == mr.check_generation else {
    raise @domain.StaleVersion(message=reload_message)
  }
  guard mr.status == "open" && !mr.draft else {
    raise @domain.BadRequest(message=reload_message)
  }
  guard merge_comparison_status(mr) == "current" else {
    raise @domain.BadRequest(
      message="Wait for the branch comparison to be current before approving checks.",
    )
  }
  prepare_merge_checks(pool, scope, git_dir, mr, actor~, reapprove=true)
  pool.with_transaction(tx => {
    ignore(@store.poll_checks(tx, mr.id))
    merge_activity(tx, mr, Some(actor.id), "checks_approved")
  })
}

///|
pub type MergeReadiness = @v1.MergeReadiness

///|
pub async fn observe_merge_checks(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  number : Int64,
) -> (MergeRequest, Array[MergeCheck], MergeReadiness) {
  @repository.require_repository_read(pool, Some(actor), scope)
  let mr = require_merge_request(pool, scope, number)
  let revision = if mr.head_sha is None {
    None
  } else {
    Some(current_comparison(mr))
  }
  let readiness : MergeReadiness = if mr.job_status == "pending" ||
    mr.job_status == "running" {
    Blocked(
      code="merge_in_progress",
      message="A merge is already queued or running.",
    )
  } else {
    merge_readiness(pool, scope, mr, revision)
  }
  @repository.require_repository_read(pool, Some(actor), scope)
  (mr, merge_checks(pool, mr), readiness)
}

///|
fn incomplete_required_check(
  state : String,
  message : String,
) -> MergeReadiness {
  match state {
    "awaiting_approval" => Blocked(code="checks_approval_required", message~)
    "completed" | "error" => Blocked(code="checks_failed", message~)
    _ => Waiting(code="checks_pending", message~)
  }
}

///|
async fn merge_checks_readiness(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> MergeReadiness {
  guard @store.current_check_inputs(pool, mr.id, scope.id, mr) is Some(policy) else {
    return Blocked(
      code="stale_head",
      message="Merge request inputs changed; reload before merging.",
    )
  }
  if policy == "strict" && mr.merge_base_sha != mr.target_sha {
    return Blocked(
      code="branch_update_required",
      message="Update the source branch with the latest target before merging.",
    )
  }
  let missing = @store.incomplete_check(pool, mr.id, scope.id, mr.target)
  let whole = if missing is Some(row) {
    let path : String = row.workflow_path
    incomplete_required_check(
      row.state,
      "Required check has not passed: " + path,
    )
  } else {
    Ready
  }
  if whole is Blocked(..) {
    return whole
  }
  let named = named_results_readiness(pool, scope, mr)
  let workflow_readiness = if named is Blocked(..) || whole is Ready {
    named
  } else {
    whole
  }
  if workflow_readiness is Blocked(..) {
    return workflow_readiness
  }
  let external = external_statuses_readiness(pool, scope, mr)
  if external is Blocked(..) || workflow_readiness is Ready {
    external
  } else {
    workflow_readiness
  }
}
