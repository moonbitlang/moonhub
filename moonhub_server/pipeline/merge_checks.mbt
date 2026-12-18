///|
pub async fn request_merge_check_run_cancellation(
  tx : @database.DbTransaction,
  merge_request_id : Int64,
) -> Unit {
  ignore(
    tx.execute(
      "UPDATE pipeline_current_run SET cancel_requested = 1, updated_at = datetime('now') WHERE merge_check_id IN (SELECT id FROM merge_check WHERE merge_request_id = ?) AND status <> 'completed' AND cancel_requested = 0",
      params=[merge_request_id],
    ),
  )
}

///|
async fn cancel_obsolete_merge_checks(
  pool : @database.Database,
  mr : @collaboration.MergeRequest,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let obsolete = tx.query_all(
        "SELECT c.id FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id WHERE m.id = ? AND (m.status <> 'open' OR m.draft = 1 OR c.version <> m.current_version OR c.generation <> m.check_generation OR (c.automatic = 0 AND NOT EXISTS (SELECT 1 FROM branch_required_check b WHERE b.repository_id = m.repository_id AND b.branch = m.target_branch AND b.workflow_path = c.workflow_path))) AND c.state IN ('pending', 'awaiting_approval', 'queued', 'running', 'error')",
        params=[mr.id],
      )
      for row in obsolete {
        let id : Int64 = row.get_name("id")
        for
          run in tx.query_all(
            "SELECT id FROM pipeline_current_run WHERE merge_check_id = ? AND status <> 'completed'",
            params=[id],
          ) {
          @runtime.cancel_run_in_transaction(tx, run.get_name("id"))
        }
        ignore(
          tx.execute(
            "UPDATE merge_check SET state = 'completed', conclusion = 'cancelled' WHERE id = ? AND state IN ('pending', 'awaiting_approval', 'error')",
            params=[id],
          ),
        )
      }
    })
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
  let pin = "refs/moonhub/mr/\{mr.id}/\{mr.version}/candidate"
  let (code, saved) = @gitops.merge_git_command(git_dir, [
    "rev-parse", "--verify", "--quiet", pin,
  ])
  if code == 0 {
    let sha = saved.trim().to_owned()
    guard @gitops.valid_commit_sha(sha) else {
      raise @domain.BadRequest(
        message="Could not read the merge check snapshot.",
      )
    }
    return sha
  }
  let tree = @gitops.saved_merge_tree(git_dir, revision)
  let sha = @gitops.merge_git(
      git_dir,
      [
        "commit-tree",
        tree,
        "-p",
        revision.target_sha,
        "-p",
        revision.source_sha,
      ],
      input="Check merge request !\{mr.number}, version \{mr.version}\n",
    )
    .trim()
    .to_owned()
  guard @gitops.valid_commit_sha(sha) else {
    raise @domain.BadRequest(
      message="Could not create the merge check snapshot.",
    )
  }
  sha
}

///|
async fn pin_merge_check_snapshot(
  git_dir : String,
  mr : @collaboration.MergeRequest,
  sha : String,
) -> Bool {
  let candidate = "refs/moonhub/mr/\{mr.id}/\{mr.version}/candidate"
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
        input="create \{candidate} \{sha}\n",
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
  live.version == mr.version &&
  live.check_generation == mr.check_generation &&
  live.comparison_requested == mr.comparison_requested &&
  @collaboration.merge_comparison_status(live) == "current"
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
  ignore(@runtime.require_run_author(pool, actor, scope.repo))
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
    guard merge_check_input_current(pool, scope, mr) else { return true }
    @collaboration.require_current_merge_comparison(
      pool,
      git_dir,
      mr,
      mr.version,
    )
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE merge_check SET state = 'completed', conclusion = 'skipped', last_error = '' WHERE id = ? AND state = 'pending' AND run_number IS NULL AND EXISTS (SELECT 1 FROM branch_rule WHERE repository_id = ? AND branch = ? AND merge_queue = 1)",
          params=[check_id, scope.id, mr.target],
        ),
      )
    })
    return true
  }
  let definition = read_workflow_definition(git_dir, sha, source)
  let context : @workflow.RunContext = {
    repository: scope.repo.owner + "/" + scope.repo.name,
    sha,
    event_name: "pull_request",
    head_ref: mr.source,
    base_ref: mr.target,
    inputs: Map([]),
    variables: Map([]),
    release_tag: None,
    event: None,
  }
  let definition = @workflow.resolve_context(definition, context)
  let freeze = @runtime.source_archive_needs_freeze(git_dir, sha, definition)
  guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
    return false
  }
  defer lock.close()
  @repository.require_current_scope(pool, scope)
  guard merge_check_input_current(pool, scope, mr) else { return true }
  @collaboration.require_current_merge_comparison(pool, git_dir, mr, mr.version)
  let actor = @identity.active_user_by_name(pool, actor_name)
  ignore(@runtime.require_run_author(pool, actor, scope.repo))
  let eligible = pool.with_client(client => {
    client.query_opt(
      "SELECT id FROM merge_check WHERE id = ? AND state = 'pending' AND run_number IS NULL AND requested_by_user_id = ?",
      params=[check_id, actor.id],
    )
    is Some(_)
  })
  guard eligible else { return true }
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
      ignore(@runtime.require_run_author(pool, actor, scope.repo))
      let committed = pool.with_client(client => {
        client.with_transaction(tx => {
          guard tx.query_opt(
              "SELECT c.id FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id WHERE c.id = ? AND c.state = 'pending' AND c.run_number IS NULL AND m.status = 'open' AND m.draft = 0 AND c.version = m.current_version AND c.generation = m.check_generation AND c.requested_by_user_id = ? AND m.comparison_requested = m.comparison_processed AND m.comparison_state = 'current'",
              params=[check_id, actor.id],
            )
            is Some(_) else {
            return false
          }
          ignore(
            insert_run_snapshot(
              tx,
              Initial(MergeCheck(check_id), {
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
                context: Some(context),
              }),
            ),
          )
          true
        })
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
  attempt : @database.DbRow,
) -> Unit {
  let id : Int64 = attempt.get_name("id")
  let version : Int64 = attempt.get_name("current_version")
  let generation : Int64 = attempt.get_name("check_generation")
  let requested : Int64 = attempt.get_name("comparison_requested")
  let deadline : Int64 = attempt.get_name("checks_poll_after")
  pool.with_client(client => {
    ignore(
      client.execute(
        (
          #|UPDATE merge_request
          #|SET checks_poll_after = MIN(checks_poll_after, CAST(strftime('%s', 'now') AS BIGINT) + 1)
          #|WHERE id = ? AND current_version = ? AND check_generation = ?
          #|  AND comparison_requested = ? AND checks_poll_after = ?
        ),
        params=[id, version, generation, requested, deadline],
      ),
    )
  })
}

///|
pub async fn run_next_merge_check(
  pool : @database.Database,
  root : String,
) -> Bool {
  let row = pool.with_client(client => {
    client.query_opt(
      (
        #|SELECT m.id, m.number, r.id AS repository_id, r.team_id, r.name, t.name_key AS owner
        #|FROM merge_request m JOIN repository r ON r.id = m.repository_id JOIN team t ON t.id = r.team_id
        #|WHERE r.ready = 1 AND m.checks_poll_after <= CAST(strftime('%s', 'now') AS BIGINT)
        #|  AND ((m.status = 'open' AND m.draft = 0) OR EXISTS (
        #|    SELECT 1 FROM merge_check c WHERE c.merge_request_id = m.id
        #|      AND (c.state IN ('pending', 'queued', 'running', 'awaiting_approval') OR EXISTS (
        #|        SELECT 1 FROM pipeline_current_run p WHERE p.merge_check_id = c.id AND p.status <> 'completed' AND p.cancel_requested = 1
        #|      ))
        #|  ))
        #|ORDER BY m.checks_poll_after, m.id LIMIT 1
      ),
    )
  })
  guard row is Some(row) else { return false }
  let id : Int64 = row.get_name("id")
  // Persist the polling cursor before awaiting Git so a broken repo cannot
  // starve other requests. Cancellation also needs no access to the Git repo.
  let attempt = pool.with_client(client => {
    guard client.query_opt(
        (
          #|UPDATE merge_request SET checks_poll_after = CAST(strftime('%s', 'now') AS BIGINT) + 5
          #|WHERE id = ? AND checks_poll_after <= CAST(strftime('%s', 'now') AS BIGINT)
          #|RETURNING id, current_version, check_generation, comparison_requested, checks_poll_after
        ),
        params=[id],
      )
      is Some(attempt) else {
      return None
    }
    let pending_cancellations = "SELECT p.id FROM merge_check c JOIN pipeline_current_run p ON p.merge_check_id = c.id WHERE c.merge_request_id = ? AND p.status <> 'completed' AND p.cancel_requested = 1"
    if client.query_opt(pending_cancellations + " LIMIT 1", params=[id])
      is Some(_) {
      client.with_transaction(tx => {
        for run in tx.query_all(pending_cancellations, params=[id]) {
          @runtime.cancel_run_in_transaction(tx, run.get_name("id"))
        }
      })
    }
    Some(attempt)
  })
  guard attempt is Some(attempt) else { return true }
  let scope : @repository.RepositoryScope = {
    id: row.get_name("repository_id"),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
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
    let mr = @collaboration.require_merge_request(
      pool,
      scope,
      row.get_name("number"),
    )
    cancel_obsolete_merge_checks(pool, mr)
    if mr.job_status == "pending" ||
      mr.job_status == "running" ||
      mr.status != "open" ||
      mr.draft ||
      mr.version == 0L ||
      @collaboration.merge_comparison_status(mr) != "current" {
      return true
    }
    let git_dir = @repository.resolve_repository_dir(root, scope.repo)
    @repository.recover_pipeline_ref_events_locked(pool, scope, git_dir)
    let event : String = pool.with_client(client => {
      client
      .query_one("SELECT workflow_event FROM merge_request WHERE id = ?", params=[
        mr.id,
      ])
      .get_name("workflow_event")
    })
    (git_dir, mr, event)
  }
  let workflows : Array[String] = []
  let revision = @collaboration.merge_revision(pool, mr)
  let (sha, snapshot_error) = try
    merge_check_snapshot(git_dir, mr, revision)
  catch {
    @domain.BadRequest(message~) | @gitops.Failure(message~) => ("", message)
    err => raise err
  } noraise {
    sha => (sha, "")
  }
  if snapshot_error.is_empty() {
    let output = @gitops.merge_git(git_dir, [
      "ls-tree", sha, ".github/workflows/",
    ])
    let paths = @domain.split_lines(output)
    guard paths.length() <= 64 else {
      raise @domain.BadRequest(
        message="candidate contains more than 64 workflow files",
      )
    }
    let mut changes : Array[String]? = None
    let mut changes_loaded = false
    for line in paths {
      guard line.split_once("\t") is Some((_, entry)) else { continue }
      let path = entry.to_owned()
      guard path.has_suffix(".yml") || path.has_suffix(".yaml") else {
        continue
      }
      try {
        @runtime.validate_workflow_path(path)
        let source = read_workflow_source(git_dir, sha, path)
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
    guard merge_check_input_current(pool, scope, mr) else { return true }
    if snapshot_error.is_empty() && !pin_merge_check_snapshot(git_dir, mr, sha) {
      // Another worker already prepared this version's immutable candidate.
      return true
    }
    @collaboration.prepare_merge_checks(pool, scope, mr, workflows~)
    pool.with_client(client => {
      client.query_all(
        "SELECT c.id, c.workflow_path, c.requested_by_user_id, u.name_key FROM merge_check c JOIN merge_request m ON m.id = c.merge_request_id JOIN \"user\" u ON u.id = c.requested_by_user_id WHERE m.id = ? AND m.status = 'open' AND m.draft = 0 AND c.version = m.current_version AND c.generation = m.check_generation AND c.state = 'pending' AND c.retry_after <= CAST(strftime('%s', 'now') AS BIGINT) ORDER BY c.id LIMIT 16",
        params=[mr.id],
      )
    })
  }
  for check in checks {
    let check_id : Int64 = check.get_name("id")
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
        check.get_name("name_key"),
        check.get_name("workflow_path"),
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
        pool.with_client(client => {
          ignore(
            client.execute(
              "UPDATE merge_check SET state = 'error', last_error = ? WHERE id = ? AND state = 'pending' AND requested_by_user_id = ?",
              params=[
                message,
                check_id,
                (check.get_name("requested_by_user_id") : Int64),
              ],
            ),
          )
        })
      }
    } noraise {
      handled =>
        if !handled {
          defer_busy_merge_check(pool, attempt)
          return true
        }
    }
  }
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
  let query =
    #|SELECT m.number, m.status, m.draft, c.run_number, p.status AS run_status,
    #|  c.version = m.current_version AND c.generation = m.check_generation AS current_check,
    #|  EXISTS (SELECT 1 FROM merge_job j WHERE j.merge_request_id = m.id AND j.status IN ('pending', 'running')) AS merging,
    #|  c.automatic = 1 OR EXISTS (SELECT 1 FROM branch_required_check b WHERE b.repository_id = m.repository_id AND b.branch = m.target_branch AND b.workflow_path = c.workflow_path) AS enabled
    #|FROM merge_check c
    #|JOIN merge_request m ON m.id = c.merge_request_id
    #|JOIN pipeline_current_run p ON p.repository_id = m.repository_id AND p.number = c.run_number AND p.merge_check_id = c.id
    #|WHERE c.id = ? AND m.repository_id = ?
  let row = tx.query_opt(query, params=[check_id, repository_id])
  guard row is Some(row) else {
    raise @domain.BadRequest(
      message="This check is no longer available to rerun. View the pull request for its current checks.",
    )
  }
  guard (row.get_name("status") : String) == "open" else {
    raise @domain.BadRequest(
      message="This pull request is no longer open. View the pull request for its check history.",
    )
  }
  guard !(row.get_name("draft") : Bool) else {
    raise @domain.BadRequest(
      message="Mark this pull request ready for review to run its checks.",
    )
  }
  guard (row.get_name("current_check") : Bool) &&
    (row.get_name("enabled") : Bool) else {
    raise @domain.BadRequest(
      message="This check is out of date. Run checks for the current pull request.",
    )
  }
  guard !(row.get_name("merging") : Bool) else {
    raise @domain.BadRequest(
      message="A merge is in progress. View the pull request for its merge status.",
    )
  }
  guard (row.get_name("run_status") : String) == "completed" else {
    raise @domain.BadRequest(
      message="A newer attempt of this check is queued or running. Wait for it to finish, then retry.",
    )
  }
  guard !(selection is FailedJobs || from_merge_request) ||
    (row.get_name("run_number") : @runtime.RunNumber) == previous_number else {
    raise @domain.BadRequest(
      message=if from_merge_request {
        "This check has a newer attempt. Refresh the pull request and rerun the current check."
      } else {
        "Rerun failed jobs from the latest attempt, or rerun the full check on this attempt."
      },
    )
  }
  row.get_name("number")
}

///|
async fn validate_merge_check_rerun_refs(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr_number : Int64,
) -> Unit {
  let mr = @collaboration.require_merge_request(pool, scope, mr_number)
  let revision = @collaboration.merge_revision(pool, mr)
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
      message="The source or target branch changed. Open the pull request and run checks for its current version.",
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
