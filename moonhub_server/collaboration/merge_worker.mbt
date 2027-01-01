///|
async fn finish_merge(
  pool : @database.Database,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  sha : String,
) -> Unit {
  pool.with_transaction(tx => finish_merge_in_transaction(tx, mr, actor_id, sha))
  wake_merge_comparison_worker()
}

///|
async fn finish_merge_in_transaction(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  sha : String,
  batch_base~ : String? = None,
  from_queue~ : Bool = false,
  published_target~ : String = mr.target,
) -> Unit {
  let changed = @store.mark_merged(tx, sha, mr.id, actor_id)
  if changed == 0 {
    return
  }
  guard @store.succeed_job(tx, mr.id, sha, actor_id) is Some(publication_order) else {
    raise @domain.StaleVersion(
      message="publication no longer matches the merge job",
    )
  }
  ignore(@store.merge_group(tx, sha, mr.id))
  ignore(@store.obsolete_merge_request_groups(tx, mr.id))
  ignore(@store.leave_queue(tx, mr.id))
  if changed == 1 {
    ignore(@store.poll_branch(tx, mr.repository_id, published_target))
    if !from_queue || batch_base is Some(_) {
      @repository.record_merged_ref(
        tx,
        mr.repository_id,
        actor_id,
        mr.id,
        published_target,
        sha,
        publication_order,
        previous=batch_base.unwrap_or(mr.target_sha.unwrap_or("")),
      )
    }
    merge_activity(tx, mr, Some(actor_id), "merged", body=sha)
    auto_retarget_children_in_transaction(
      tx,
      mr,
      actor_id,
      new_target=published_target,
    )
    for number in closing_issue_numbers(mr.description) {
      let issue = @store.closing_issue(tx, mr.repository_id, number)
      if issue is Some(issue) {
        let id : Int64 = issue.id
        ignore(@store.close_issue(tx, id))
        ignore(
          @store.record_close(
            tx,
            id,
            actor_id,
            "Closed by merge request !\{mr.number}.",
          ),
        )
      }
    }
  }
}

///|
async fn recover_merge(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  result : String,
) -> Bool {
  let (code, output) = @gitops.merge_git_command(git_dir, [
    "rev-parse",
    "--verify",
    "--quiet",
    "refs/moonhub/merges/\{mr.id}",
  ])
  if code == 1 {
    return false
  }
  guard code == 0 else {
    raise @domain.BadRequest(message="cannot inspect merge recovery receipt")
  }
  if !@gitops.valid_commit_sha(result) || output.trim() != result {
    fail_merge(
      pool, mr, actor_id, "merge recovery marker does not match the recorded commit; operator inspection required",
    )
    return true
  }
  finish_merge(pool, mr, actor_id, result)
  true
}

///|
async fn validate_merging_actor(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor_id : @domain.UserId,
) -> @domain.CurrentUser {
  let actor_name : String = {
    let row = @store.actor_name(pool, actor_id)
    guard row is Some(row) else {
      raise @domain.Forbidden(message="the merging user is no longer active")
    }
    row.name_key
  }
  let actor = @identity.active_user_by_name(pool, actor_name)
  guard actor.id == actor_id else {
    raise @domain.Forbidden(message="the merging account changed")
  }
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="merge permission was revoked")
  }
  actor
}

///|
async fn validate_merge_job(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  job : @store.JobState,
) -> (@domain.CurrentUser, MergeRevision) {
  let actor = validate_merging_actor(pool, scope, actor_id)
  guard merge_queue_policy(pool, scope.id, mr.target) is None else {
    raise @domain.BadRequest(
      message="the target now requires the merge queue; add this request to the queue",
    )
  }
  guard job.push_current &&
    mr.head_sha == Some(job.expected_head_sha) &&
    mr.target == job.expected_target_branch &&
    mr.edit_version.0 == job.expected_edit_version else {
    raise @domain.StaleVersion(
      message="Merge head, target or issue closure confirmation changed.",
    )
  }
  require_current_merge_comparison(pool, git_dir, mr)
  let revision = current_comparison(mr)
  let blocker = merge_blocker(pool, scope, mr, revision)
  guard blocker.is_empty() else { raise @domain.BadRequest(message=blocker) }
  (actor, revision)
}

///|
// Valid name keys are ASCII. Only the email local part has a 64-byte limit.
fn account_git_identity(
  id : @domain.UserId,
  name_key : String,
) -> @gitops.GitIdentity {
  let prefix = "\{id.0}+"
  let suffix = name_key[:(64 - prefix.length()).min(name_key.length())]
  { name: name_key, email: "\{prefix}\{suffix}@users.noreply.moonhub.invalid", }
}

///|
async fn prepare_merge_commit(
  git_dir : String,
  mr : MergeRequest,
  revision : MergeRevision,
  actor : @domain.CurrentUser,
) -> String {
  let tree = @gitops.saved_merge_tree(git_dir, revision)
  let identity = account_git_identity(actor.id, actor.name_key)
  @gitops.create_commit(
    git_dir,
    tree~,
    parents=[revision.target_sha, revision.source_sha],
    message="Merge request !\{mr.number}: \{mr.title}\n\nMerged by \{actor.name_key}.\n",
    author=identity,
    committer=identity,
    failure_message="could not create merge commit",
  )
}

///|
// The intent transaction commits authorization. Keep the account, team and
// membership locks through that commit, and never hold them during Git I/O.
async fn can_publish_merge(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  actor : @domain.UserId,
) -> Bool {
  guard @repo_db.access_tx(tx, actor, scope.repo.owner, scope.repo.name)
    is Some(access) else {
    return false
  }
  access.id == scope.id &&
  access.team_id == scope.team_id &&
  (access.is_site_admin || access.role is Some("owner" | "admin"))
}

///|
async fn publish_merge_commit(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  revision : MergeRevision,
  result : String,
  job_id : Int64,
) -> Unit {
  // The intent precedes Git. Commit the marker and target update atomically so
  // recovery survives a crash followed by another push to the target.
  pool.with_transaction(tx => {
    guard can_publish_merge(tx, scope, actor_id) else {
      raise @domain.Forbidden(message="merge permission was revoked")
    }
    guard @store.save_result(
        tx,
        result,
        mr.id,
        actor_id,
        job_id,
        revision.target_sha,
        queued=false,
      ) ==
      1 else {
      raise @domain.StaleVersion(message="merge job changed before publication")
    }
  })
  let source_sha = revision.source_sha
  let target_sha = revision.target_sha
  ignore(
    @gitops.merge_git(
      git_dir,
      ["update-ref", "--no-deref", "--stdin"],
      input="start\nverify refs/heads/\{mr.source} \{source_sha}\nupdate refs/heads/\{mr.target} \{result} \{target_sha}\ndelete refs/pull/\{mr.number}/merge\ncreate refs/moonhub/merges/\{mr.id} \{result}\nprepare\ncommit\n",
    ),
  )
  finish_merge(pool, mr, actor_id, result)
}

///|
priv enum MergeJobStep {
  Idle
  Processed
  Busy
}

///|
pub async fn run_next_merge_job(
  pool : @database.Database,
  root : String,
) -> Bool {
  run_next_merge_job_step(pool, root) is Processed
}

///|
async fn run_next_merge_job_step(
  pool : @database.Database,
  root : String,
) -> MergeJobStep {
  let row = @store.next_job(pool)
  guard row is Some(row) else { return Idle }
  let scope : @repository.RepositoryScope = {
    id: row.repository_id,
    team_id: row.team_id,
    repo: { owner: row.owner, name: row.name, },
  }
  guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
    return Busy
  }
  defer work.close()
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    return Busy
  }
  defer lifetime.close()
  let number = row.number
  let (git_dir, mr, actor_id, intent) = {
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      return Busy
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    let git_dir = @repository.resolve_repository_dir(root, scope.repo)
    @repository.recover_ref_events_locked(pool, scope, git_dir)
    let mr = require_merge_request(pool, scope, number)
    if mr.job_status != "pending" && mr.job_status != "running" {
      return Idle
    }
    let job = @store.job(pool, mr.id).unwrap()
    let actor_id : @domain.UserId = job.actor_id
    let previous : String = job.result_sha
    if recover_merge(pool, git_dir, mr, actor_id, previous) {
      return Processed
    }
    {
      let _ = @store.run_job(pool, mr.id)
    }
    (git_dir, mr, actor_id, job)
  }
  try {
    let (actor, revision) = {
      guard @repository.try_repository_write_lock(root, scope.repo)
        is Some(lock) else {
        return Busy
      }
      defer lock.close()
      @repository.require_current_scope(pool, scope)
      validate_merge_job(pool, scope, git_dir, mr, actor_id, intent)
    }
    let result = prepare_merge_commit(git_dir, mr, revision, actor)
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      return Busy
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    @repository.recover_ref_events_locked(pool, scope, git_dir)
    let current = require_merge_request(pool, scope, number)
    guard current.id == mr.id &&
      current.edit_version == mr.edit_version &&
      current.job_status == "running" else {
      raise @domain.StaleVersion(
        message="merge request changed before publication",
      )
    }
    let (_, live) = validate_merge_job(
      pool, scope, git_dir, current, actor_id, intent,
    )
    guard live.target_sha == revision.target_sha &&
      live.merge_tree == revision.merge_tree else {
      raise @domain.StaleVersion(
        message="Merge target advanced during preparation.",
      )
    }
    publish_merge_commit(
      pool,
      scope,
      git_dir,
      current,
      actor_id,
      live,
      result,
      intent.job_id,
    )
  } catch {
    err if @async.is_being_cancelled() => {
      @async.pause()
      raise err
    }
    err => {
      let lock = @repository.repository_write_lock(root, scope.repo)
      defer lock.close()
      @repository.require_current_scope(pool, scope)
      println("merge request \{mr.id} failed: \{err}")
      guard @store.job(pool, mr.id) is Some(job) &&
        job.actor_id == actor_id &&
        job.job_id == intent.job_id else {
        return Processed
      }
      let result = job.result_sha
      if !recover_merge(pool, git_dir, mr, actor_id, result) {
        let message = match err {
          @domain.BadRequest(message~)
          | @domain.StaleVersion(message~)
          | @gitops.Failure(message~)
          | @domain.NotFound(message~)
          | @domain.Forbidden(message~)
          | @domain.Unauthorized(message~) => message
          @gitops.InternalFailure(_) => @domain.merge_error_message
          _ => "merge failed; retry after inspecting the branches"
        }
        fail_merge(pool, mr, actor_id, message)
      }
    }
  }
  Processed
}

///|
async fn fail_merge(
  pool : @database.Database,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  message : String,
) -> Unit {
  pool.with_transaction(tx => {
    let changed = @store.fail_job(tx, message, mr.id)
    if changed == 1 {
      merge_activity(tx, mr, Some(actor_id), "merge_failed", body=message)
    }
  })
}

///|
let merge_worker_cond : @async.CondVar = @async.CondVar::Cond()

///|
let merge_worker_generation : Ref[Int64] = Ref(0L)

///|
pub fn wake_merge_worker() -> Unit {
  merge_worker_generation.val += 1L
  merge_worker_cond.broadcast()
}

///|
fn spawn_wakeup_worker(
  group : @async.TaskGroup[Unit],
  cond : @async.CondVar,
  generation : Ref[Int64],
  step : async () -> MergeJobStep,
  idle_wait_ms~ : Int32 = 1000,
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    let mut busy_backoff = 10
    for ;; {
      let seen = generation.val
      match step() {
        Processed => busy_backoff = 10
        result if seen == generation.val => {
          let wait_ms = if result is Busy {
            let cur = busy_backoff
            busy_backoff = (busy_backoff * 2).min(200)
            cur
          } else {
            busy_backoff = 10
            idle_wait_ms
          }
          ignore(@async.with_timeout_opt(wait_ms, () => cond.wait()))
        }
        _ => ()
      }
    }
  })
}

///|
pub fn start_merge_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
  on_queue_group~ : () -> Unit = () => (),
  idle_wait_ms~ : Int32 = 1000,
) -> Unit {
  spawn_wakeup_worker(
    group,
    merge_worker_cond,
    merge_worker_generation,
    () => {
      let q = run_next_merge_queue_step(pool, root, on_queue_group~) catch {
        err => {
          println("merge queue worker error: \{err}")
          Idle
        }
      }
      let j = run_next_merge_job_step(pool, root) catch {
        err => {
          println("merge worker error: \{err}")
          Idle
        }
      }
      if q is Processed || j is Processed {
        Processed
      } else if q is Busy || j is Busy {
        Busy
      } else {
        Idle
      }
    },
    idle_wait_ms~,
  )
}
