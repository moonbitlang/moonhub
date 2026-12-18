///|
async fn finish_merge(
  pool : @database.Database,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  sha : String,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(tx => {
      finish_merge_in_transaction(tx, mr, actor_id, sha)
    })
  })
}

///|
async fn finish_merge_in_transaction(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  sha : String,
  batch_base~ : String? = None,
  from_queue~ : Bool = false,
) -> Unit {
  let changed = tx.execute(
    "UPDATE merge_request SET status = 'merged', merged_sha = ?, updated_at = datetime('now') WHERE id = ? AND status <> 'merged'",
    params=[sha, mr.id],
  )
  let _ = tx.execute(
    "UPDATE merge_job SET status = 'succeeded', last_error = NULL, updated_at = datetime('now') WHERE merge_request_id = ?",
    params=[mr.id],
  )
  ignore(
    tx.execute(
      "UPDATE merge_queue_group SET state = 'merged' WHERE head_sha = ? AND state IN ('pending', 'checking', 'obsolete') AND id IN (SELECT batch_group_id FROM merge_queue_entry WHERE merge_request_id = ? AND active = 1)",
      params=[sha, mr.id],
    ),
  )
  ignore(
    tx.execute(
      "UPDATE merge_queue_entry SET active = 0 WHERE merge_request_id = ? AND active = 1",
      params=[mr.id],
    ),
  )
  if changed == 1 {
    ignore(
      tx.execute(
        "UPDATE merge_queue_entry SET poll_after = 0 WHERE id IN (SELECT q.id \{active_queue_entries})",
        params=[mr.repository_id, mr.target],
      ),
    )
    if !from_queue || batch_base is Some(_) {
      @repository.record_merged_ref(
        tx,
        mr.repository_id,
        actor_id,
        mr.id,
        mr.target,
        sha,
        previous=batch_base.unwrap_or(""),
      )
    }
    merge_activity(tx, mr, Some(actor_id), "merged", body=sha)
    for number in closing_issue_numbers(mr.description) {
      let issue = tx.query_opt(
        "SELECT id FROM issue WHERE repository_id = ? AND number = ? AND status = 'open'",
        params=[mr.repository_id, number],
      )
      if issue is Some(issue) {
        let id : Int64 = issue.get_name("id")
        ignore(
          tx.execute(
            "UPDATE issue SET status = 'closed', closed_at = datetime('now'), edit_version = edit_version + 1, updated_at = datetime('now') WHERE id = ? AND status = 'open'",
            params=[id],
          ),
        )
        ignore(
          tx.execute(
            "INSERT INTO issue_activity (issue_id, actor_id, kind, body) VALUES (?, ?, 'close', ?)",
            params=[id, actor_id, "Closed by merge request !\{mr.number}."],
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
  let actor_name : String = pool.with_client(client => {
    let row = client.query_opt(
      "SELECT name_key FROM \"user\" WHERE id = ? AND status = 'active'",
      params=[actor_id],
    )
    guard row is Some(row) else {
      raise @domain.Forbidden(message="the merging user is no longer active")
    }
    row.get_name("name_key")
  })
  let actor = @identity.active_user_by_name(pool, actor_name)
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
  version : Int64,
) -> (@domain.CurrentUser, MergeRevision) {
  let actor = validate_merging_actor(pool, scope, actor_id)
  guard merge_queue_policy(pool, scope.id, mr.target) is None else {
    raise @domain.BadRequest(
      message="the target now requires the merge queue; add this request to the queue",
    )
  }
  require_current_merge_comparison(pool, git_dir, mr, version)
  let revision = merge_revision(pool, mr)
  let blocker = merge_blocker(pool, scope, mr, revision)
  guard blocker.is_empty() else { raise @domain.BadRequest(message=blocker) }
  (actor, revision)
}

///|
async fn prepare_merge_commit(
  git_dir : String,
  mr : MergeRequest,
  revision : MergeRevision,
  actor : @domain.CurrentUser,
) -> String {
  let tree = @gitops.saved_merge_tree(git_dir, revision)
  let (code, output) = @gitops.merge_git_command(
    git_dir,
    ["commit-tree", tree, "-p", revision.target_sha, "-p", revision.source_sha],
    input="Merge request !\{mr.number}: \{mr.title}\n\nMerged by \{actor.name_key}.\n",
  )
  let result = output.trim().to_owned()
  guard code == 0 && @gitops.valid_commit_sha(result) else {
    raise @domain.BadRequest(message="could not create merge commit")
  }
  result
}

///|
async fn publish_merge_commit(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  revision : MergeRevision,
  result : String,
) -> Unit {
  // The intent precedes Git. Commit the marker and target update atomically so
  // recovery survives a crash followed by another push to the target.
  pool.with_client(client => {
    let _ = client.execute(
      "UPDATE merge_job SET result_sha = ?, updated_at = datetime('now') WHERE merge_request_id = ?",
      params=[result, mr.id],
    )
  })
  let source_sha = revision.source_sha
  let target_sha = revision.target_sha
  ignore(
    @gitops.merge_git(
      git_dir,
      ["update-ref", "--no-deref", "--stdin"],
      input="start\nverify refs/heads/\{mr.source} \{source_sha}\nupdate refs/heads/\{mr.target} \{result} \{target_sha}\ncreate refs/moonhub/merges/\{mr.id} \{result}\nprepare\ncommit\n",
    ),
  )
  finish_merge(pool, mr, actor_id, result)
}

///|
pub async fn run_next_merge_job(
  pool : @database.Database,
  root : String,
) -> Bool {
  let row = pool.with_client(client => {
    client.query_opt(
      "SELECT j.merge_request_id, j.actor_id, j.version, r.id AS repository_id, r.team_id, r.name, t.name_key AS owner, m.number FROM merge_job AS j JOIN merge_request AS m ON m.id = j.merge_request_id JOIN repository AS r ON r.id = m.repository_id JOIN team AS t ON t.id = r.team_id WHERE j.status IN ('pending', 'running') AND NOT EXISTS (SELECT 1 FROM merge_queue_entry q WHERE q.merge_request_id = j.merge_request_id AND q.active = 1) ORDER BY j.updated_at, j.merge_request_id LIMIT 1",
    )
  })
  guard row is Some(row) else { return false }
  let scope : @repository.RepositoryScope = {
    id: row.get_name("repository_id"),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
  }
  guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
    return false
  }
  defer work.close()
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    return false
  }
  defer lifetime.close()
  let number = row.get_name("number")
  let (git_dir, mr, actor_id, version) = {
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      return false
    }
    defer lock.close()
    @repository.require_current_scope(pool, scope)
    let git_dir = @repository.resolve_repository_dir(root, scope.repo)
    @repository.recover_ref_events_locked(pool, scope, git_dir)
    let mr = require_merge_request(pool, scope, number)
    if mr.job_status != "pending" && mr.job_status != "running" {
      return false
    }
    let job = pool.with_client(client => {
      client
      .query_opt(
        "SELECT actor_id, version, COALESCE(result_sha, '') AS result_sha FROM merge_job WHERE merge_request_id = ?",
        params=[mr.id],
      )
      .unwrap()
    })
    let actor_id : @domain.UserId = job.get_name("actor_id")
    let version : Int64 = job.get_name("version")
    let previous : String = job.get_name("result_sha")
    if recover_merge(pool, git_dir, mr, actor_id, previous) {
      return true
    }
    pool.with_client(client => {
      let _ = client.execute(
        "UPDATE merge_job SET status = 'running', updated_at = datetime('now') WHERE merge_request_id = ?",
        params=[mr.id],
      )
    })
    (git_dir, mr, actor_id, version)
  }
  try {
    let (actor, revision) = {
      guard @repository.try_repository_write_lock(root, scope.repo)
        is Some(lock) else {
        return false
      }
      defer lock.close()
      @repository.require_current_scope(pool, scope)
      validate_merge_job(pool, scope, git_dir, mr, actor_id, version)
    }
    let result = prepare_merge_commit(git_dir, mr, revision, actor)
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      return false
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
      pool, scope, git_dir, current, actor_id, version,
    )
    publish_merge_commit(pool, git_dir, current, actor_id, live, result)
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
      let result : String = pool.with_client(client => {
        client
        .query_opt(
          "SELECT COALESCE(result_sha, '') AS result_sha FROM merge_job WHERE merge_request_id = ?",
          params=[mr.id],
        )
        .unwrap()
        .get_name("result_sha")
      })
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
  true
}

///|
async fn fail_merge(
  pool : @database.Database,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  message : String,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let changed = tx.execute(
        "UPDATE merge_job SET status = 'failed', last_error = ?, updated_at = datetime('now') WHERE merge_request_id = ? AND status IN ('pending', 'running')",
        params=[message, mr.id],
      )
      if changed == 1 {
        merge_activity(tx, mr, Some(actor_id), "merge_failed", body=message)
      }
    })
  })
}

///|
pub fn start_merge_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      let queue_processed = run_next_merge_queue(pool, root) catch {
        err => {
          println("merge queue worker error: \{err}")
          false
        }
      }
      let processed = run_next_merge_job(pool, root) catch {
        err => {
          println("merge worker error: \{err}")
          false
        }
      }
      if !processed && !queue_processed {
        @async.sleep(1000)
      }
    }
  })
}
