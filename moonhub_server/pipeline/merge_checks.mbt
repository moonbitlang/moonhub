///|
pub async fn request_merge_check_run_cancellation(
  tx : @database.DbTransaction,
  merge_request_id : Int64,
) -> Unit {
  ignore(@queries.cancel_merge_runs(tx, merge_request_id))
}

///|
async fn cancel_obsolete_merge_checks(
  pool : @database.Database,
  mr : @collaboration.MergeRequest,
) -> Unit {
  guard @queries.has_obsolete_checks(pool, mr.id) else { return }
  pool.with_transaction(tx => {
    let obsolete = @queries.obsolete_checks(tx, mr.id)
    for row in obsolete {
      let id : Int64 = row.id
      for run in @queries.active_check_runs(tx, id) {
        @runtime.cancel_run_in_transaction(tx, run.id)
      }
      ignore(@check_db.retire_check(tx, id))
    }
  })
}

///|
// Construct the candidate from the saved comparison outside the write lock.
async fn merge_check_snapshot(
  git_dir : String,
  mr : @collaboration.MergeRequest,
  revision : @gitops.Revision,
) -> String {
  guard revision.block_reason.is_empty() else {
    raise @domain.BadRequest(
      message="Resolve merge conflicts before running checks.",
    )
  }
  let pin = "refs/pull/\{mr.number}/merge"
  let (code, saved) = @gitops.merge_git_command(git_dir, [
    "rev-parse", "--verify", "--quiet", pin,
  ])
  if code == 0 {
    let sha = saved.trim().to_owned()
    guard @gitops.matches_test_merge(git_dir, revision, sha) else {
      raise @domain.BadRequest(
        message="The saved test merge does not match the expected parents and tree.",
      )
    }
    return sha
  }
  let tree = @gitops.saved_merge_tree(git_dir, revision)
  @gitops.create_commit(
    git_dir,
    tree~,
    parents=[revision.target_sha, revision.source_sha],
    message="Check merge request !\{mr.number} at \{revision.source_sha}\n",
    author=@gitops.system_git_identity,
    committer=@gitops.system_git_identity,
    failure_message="Could not create the merge check snapshot.",
  )
}

///|
async fn pin_merge_check_snapshot(
  git_dir : String,
  mr : @collaboration.MergeRequest,
  revision : @gitops.Revision,
  sha : String,
) -> Bool {
  guard @gitops.matches_test_merge(git_dir, revision, sha) else {
    raise @domain.BadRequest(message="Invalid test merge parents or tree.")
  }
  let candidate = "refs/pull/\{mr.number}/merge"
  let (status, saved) = @gitops.merge_git_command(git_dir, [
    "rev-parse", "--verify", "--quiet", candidate,
  ])
  if status == 0 && saved.trim() != sha {
    return false
  }
  if status != 0 {
    ignore(
      @gitops.merge_git(
        git_dir,
        ["update-ref", "--no-deref", "--stdin"],
        input="verify refs/pull/\{mr.number}/head \{revision.source_sha}\ncreate \{candidate} \{sha}\n",
      ),
    )
  }
  true
}

///|
async fn merge_check_input_current(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : @collaboration.MergeRequest,
) -> Bool {
  let live = @collaboration.require_merge_request(pool, scope, mr.number)
  live.id == mr.id &&
  live.status == "open" &&
  !live.draft &&
  live.job_status != "pending" &&
  live.job_status != "running" &&
  live.head_sha == mr.head_sha &&
  live.target_sha == mr.target_sha &&
  live.target == mr.target &&
  live.check_generation == mr.check_generation &&
  live.comparison_requested == mr.comparison_requested &&
  @collaboration.merge_comparison_status(live) == "current"
}

///|
async fn authorize_merge_check_actor(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : @collaboration.MergeRequest,
  actor : @domain.CurrentUser,
) -> Bool {
  if mr.source_repository_id is Some(_) {
    let policy = @repository.fork_pr_check_policy_by_id(pool, scope.id)
    match policy {
      "disabled" => return false
      "untrusted" => {
        guard @repository.can_read_repository(pool, Some(actor), scope.repo) else {
          raise @domain.Forbidden(
            message="fork pull request author no longer has access to target repository",
          )
        }
        return true
      }
      _ => {
        ignore(@runtime.require_run_author(pool, actor, scope.repo))
        return true
      }
    }
  }
  ignore(@runtime.require_run_author(pool, actor, scope.repo))
  true
}

///|
// Return false when publication needs to retry a busy repository lock.
async fn try_create_merge_check_run(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : @collaboration.MergeRequest,
  sha : String,
  check_id : Int64,
  actor_name : String,
  workflow_path : String,
) -> Bool {
  let actor = @identity.active_user_by_name(pool, actor_name)
  guard authorize_merge_check_actor(pool, scope, mr, actor) else { return true }
  let is_fork = mr.source_repository_id is Some(_)
  @runtime.validate_workflow_path(workflow_path)
  let source = read_workflow_source(git_dir, sha, workflow_path)
  let trigger = @workflow.triggers(source)
  if trigger.merge_group &&
    !trigger.pull_request &&
    @collaboration.merge_queue_policy(pool, scope.id, mr.target) is Some(_) {
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      return false
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    @repository.recover_publication_locked(pool, scope, git_dir)
    guard merge_check_input_current(pool, scope, mr) else { return true }
    @collaboration.require_current_merge_comparison(pool, git_dir, mr)
    ignore(@check_db.skip_queue_check(pool, check_id, scope.id, mr.target))
    return true
  }
  let definition = read_workflow_definition(git_dir, sha, source)
  let run_trigger : @runtime.RunTrigger = MergeCheck(
    @runtime.MergeCheckId::new(check_id),
    head=mr.source,
    base=mr.target,
  )
  let context = run_trigger.context(scope.repo.path(), sha)
  let definition = @workflow.resolve_context(definition, context)
  let freeze = @runtime.source_archive_needs_freeze(git_dir, sha, definition)
  guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
    return false
  }
  defer lock.close()
  @repository.require_current_scope(pool, scope)
  @repository.recover_publication_locked(pool, scope, git_dir)
  guard merge_check_input_current(pool, scope, mr) else { return true }
  @collaboration.require_current_merge_comparison(pool, git_dir, mr)
  let actor = @identity.active_user_by_name(pool, actor_name)
  guard authorize_merge_check_actor(pool, scope, mr, actor) else { return true }
  let eligible = @queries.may_approve_check(pool, check_id, actor.id) is Some(_)
  guard eligible else { return true }
  if !trigger.pull_request &&
    trigger.matches_push(mr.source) &&
    @queries.link_push_check(pool, check_id, source, actor.id) {
    return true
  }
  let pin = "refs/moonhub/pipelines/mr-" + check_id.to_string()
  ignore(@gitops.merge_git(git_dir, ["update-ref", "--no-deref", pin, sha]))
  @runtime.with_source_archive(
    pool,
    git_dir,
    pin,
    sha,
    definition,
    () => {
      @repository.require_current_scope(pool, scope)
      guard authorize_merge_check_actor(pool, scope, mr, actor) else {
        return ((), false)
      }
      let committed = pool.with_transaction(tx => {
        guard @queries.lock_check_approval(tx, check_id, actor.id) is Some(_) else {
          return false
        }
        ignore(
          insert_run_snapshot(
            tx,
            Initial(run_trigger, {
              repository_id: scope.id,
              actor_id: actor.id,
              workflow_path,
              workflow_name: if definition.name.is_empty() {
                workflow_path
              } else {
                definition.name
              },
              branch: mr.source,
              sha,
              pin,
              source,
              definition,
              repository: context.repository,
            }),
            untrusted_fork=is_fork,
          ),
        )
        true
      })
      ((), committed)
    },
    freeze~,
  )
  true
}

///|
async fn defer_busy_merge_check(
  pool : @database.Database,
  attempt : @queries.CheckClaim,
) -> Unit {
  ignore(@queries.defer_check(pool, attempt))
}

///|
pub async fn run_next_merge_check(
  pool : @database.Database,
  root : String,
) -> Bool {
  let row = @queries.next_check(pool)
  guard row is Some(row) else { return false }
  let id : Int64 = row.id
  // Persist the polling cursor before awaiting Git so a broken repo cannot
  // starve other requests. Cancellation also needs no access to the Git repo.
  guard @queries.claim_check(pool, id) is Some(attempt) else { return true }
  if @queries.has_cancellations(pool, id) is Some(_) {
    pool.with_transaction(tx => {
      for run in @queries.pending_cancellations(tx, id) {
        @runtime.cancel_run_in_transaction(tx, run.id)
      }
    })
  }
  let scope : @repository.RepositoryScope = {
    id: row.repository_id,
    team_id: row.team_id,
    repo: { owner: row.owner, name: row.name, },
  }
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    defer_busy_merge_check(pool, attempt)
    return true
  }
  defer lifetime.close()
  let (git_dir, mr, event) = {
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      defer_busy_merge_check(pool, attempt)
      return true
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    let mr = @collaboration.require_merge_request(pool, scope, row.number)
    cancel_obsolete_merge_checks(pool, mr)
    if mr.job_status == "pending" || mr.job_status == "running" {
      return true
    }
    if mr.status != "open" ||
      mr.draft ||
      mr.head_sha is None ||
      @collaboration.merge_comparison_status(mr) != "current" {
      ignore(@queries.finish_check(pool, attempt))
      return true
    }
    let git_dir = @repository.resolve_repository_dir(root, scope.repo)
    @repository.recover_publication_locked(pool, scope, git_dir)
    @repository.recover_pipeline_ref_events_locked(pool, scope, git_dir)
    let event : String = @queries.merge_workflow_event(pool, mr.id)
    (git_dir, mr, event)
  }
  let workflows : Array[String] = []
  let revision = @collaboration.current_comparison(mr)
  let (sha, snapshot_error) = try
    merge_check_snapshot(git_dir, mr, revision)
  catch {
    @domain.BadRequest(message~) | @gitops.Failure(message~) => ("", message)
    err => raise err
  } noraise {
    sha => (sha, "")
  }
  if snapshot_error.is_empty() {
    let listing = list_workflow_entries(git_dir, sha)
    guard listing.total_entries <= 64 else {
      raise @domain.BadRequest(
        message="candidate contains more than 64 workflow files",
      )
    }
    let sources = read_workflow_batch(git_dir, listing.entries)
    let mut changes : Array[String]? = None
    let mut changes_loaded = false
    for entry in listing.entries {
      let path = entry.path
      try {
        @runtime.validate_workflow_path(path)
        let source = require_batched_workflow_source(sources, path)
        let trigger = @workflow.triggers(source)
        if !trigger.matches_pull_request(event, branch=mr.target) {
          continue
        }
        if !changes_loaded &&
          (
            !trigger.pull_request_filters.paths.is_empty() ||
            !trigger.pull_request_filters.paths_ignore.is_empty()
          ) {
          changes = changed_paths(
            git_dir,
            revision.base_sha,
            revision.source_sha,
          )
          changes_loaded = true
        }
        if trigger.matches_pull_request(event, branch=mr.target, paths=changes) {
          workflows.push(path)
        }
      } catch {
        // Show invalid definitions as preparation failures on this MR instead
        // of silently losing diagnostics or starving the remaining workflows.
        @workflow.InvalidWorkflow(_)
        | @domain.BadRequest(_)
        | @gitops.Failure(_) => workflows.push(path)
        err => raise err
      }
    }
  }
  let checks = {
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      defer_busy_merge_check(pool, attempt)
      return true
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    @repository.recover_publication_locked(pool, scope, git_dir)
    guard merge_check_input_current(pool, scope, mr) else { return true }
    @collaboration.require_current_merge_comparison(pool, git_dir, mr)
    if snapshot_error.is_empty() &&
      !pin_merge_check_snapshot(git_dir, mr, revision, sha) {
      // Another worker already prepared the candidate for these parents.
      return true
    }
    // Waiting checks retain their inputs independently of the candidate.
    @collaboration.prepare_merge_checks(pool, scope, git_dir, mr, workflows~)
    if snapshot_error.is_empty() {
      let unbound = @queries.needs_archive(pool, mr.id, mr.check_generation)
      if unbound {
        @gitops.archive_check(git_dir, mr.number, revision, candidate=sha)
      }
      if (unbound || mr.test_merge_sha != Some(sha)) &&
        !@queries.bind_candidate(
          pool,
          mr.id,
          revision.source_sha,
          revision.target_sha,
          mr.target,
          mr.check_generation,
          sha,
        ) {
        return true
      }
    }
    @queries.queued_checks(pool, mr.id)
  }
  for check in checks {
    let check_id : Int64 = check.id
    try {
      guard snapshot_error.is_empty() else {
        raise @domain.BadRequest(message=snapshot_error)
      }
      try_create_merge_check_run(
        pool,
        root,
        scope,
        git_dir,
        mr,
        sha,
        check_id,
        check.name_key,
        check.workflow_path,
      )
    } catch {
      err if @async.is_being_cancelled() => raise err
      err => {
        guard @repository.try_repository_write_lock(root, scope.repo)
          is Some(lock) else {
          defer_busy_merge_check(pool, attempt)
          return true
        }
        defer lock.close()
        @repository.require_current_scope(pool, scope)
        @repository.recover_publication_locked(pool, scope, git_dir)
        guard merge_check_input_current(pool, scope, mr) else { return true }
        let message = match err {
          @workflow.InvalidWorkflow(message)
          | @domain.BadRequest(message~)
          | @gitops.Failure(message~) => message
          @domain.Forbidden(_)
          | @domain.Unauthorized(_)
          | @domain.NotFound(_) =>
            "Execution permission was revoked; a repository manager must approve checks."
          _ => "Could not prepare checks; a repository manager can retry."
        }
        ignore(
          @check_db.fail_check(
            pool,
            message,
            check_id,
            (check.requested_by_user_id : Int64),
          ),
        )
      }
    } noraise {
      handled =>
        if !handled {
          defer_busy_merge_check(pool, attempt)
          return true
        }
    }
  }
  ignore(@queries.finish_check(pool, attempt))
  true
}

///|
async fn require_rerunnable_merge_check(
  tx : @database.DbReadSnapshot,
  repository_id : @domain.RepositoryId,
  check_id : Int64,
  previous_number : @runtime.RunNumber,
  selection : @runtime.RerunSelection,
  from_merge_request~ : Bool = false,
) -> Int64 {
  let row = @queries.rerun_check(tx, check_id, repository_id)
  guard row is Some(row) else {
    raise @domain.BadRequest(
      message="This check is no longer available to rerun. View the pull request for its current checks.",
    )
  }
  guard (row.status : String) == "open" else {
    raise @domain.BadRequest(
      message="This pull request is no longer open. View the pull request for its check history.",
    )
  }
  guard !(row.draft : Bool) else {
    raise @domain.BadRequest(
      message="Mark this pull request ready for review to run its checks.",
    )
  }
  guard (row.current_check : Bool) && (row.enabled : Bool) else {
    raise @domain.BadRequest(
      message="This check is out of date. Run checks for the current pull request.",
    )
  }
  guard !(row.merging : Bool) else {
    raise @domain.BadRequest(
      message="A merge is in progress. View the pull request for its merge status.",
    )
  }
  guard (row.run_status : String) == "completed" else {
    raise @domain.BadRequest(
      message="A newer attempt of this check is queued or running. Wait for it to finish, then retry.",
    )
  }
  guard !(selection is FailedJobs || from_merge_request) ||
    (row.run_number : @runtime.RunNumber) == previous_number else {
    raise @domain.BadRequest(
      message=if from_merge_request {
        "This check has a newer attempt. Refresh the pull request and rerun the current check."
      } else {
        "Rerun failed jobs from the latest attempt, or rerun the full check on this attempt."
      },
    )
  }
  row.number
}

///|
async fn validate_merge_check_rerun_refs(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr_number : Int64,
) -> Unit {
  let mr = @collaboration.require_merge_request(pool, scope, mr_number)
  let revision = @collaboration.current_comparison(mr)
  let branches_match = (@gitops.branch_sha(git_dir, mr.source) ==
  revision.source_sha &&
  @gitops.branch_sha(git_dir, mr.target) == revision.target_sha) catch {
    @gitops.Failure(_) =>
      raise @domain.BadRequest(
        message="The source or target branch is unavailable. Restore the branch before running checks.",
      )
    err => raise err
  }
  guard branches_match else {
    raise @domain.BadRequest(
      message="The source or target branch changed. Open the pull request and run checks for its current head.",
    )
  }
  guard @collaboration.merge_comparison_status(mr) == "current" else {
    raise @domain.BadRequest(
      message="Wait for the branch comparison to be current before rerunning checks.",
    )
  }
}

///|
pub fn start_merge_checks_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      let processed = run_next_merge_check(pool, root) catch {
        _ => {
          println("merge checks worker failed; retrying")
          false
        }
      }
      if !processed {
        @async.sleep(1000)
      }
    }
  })
}
