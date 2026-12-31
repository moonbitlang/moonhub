///|
pub type MergeQueuePolicy = @v1.MergeQueuePolicy

///|
pub async fn merge_queue_policy(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
  branch : String,
) -> MergeQueuePolicy? {
  @store.queue_rule(pool, repository_id, branch).bind(rule => rule.merge_queue)
}

///|
async fn invalidate_queue_groups(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  branch : String,
  from_entry~ : Int64 = 0L,
) -> Unit {
  ignore(@store.obsolete_groups(tx, repository_id, branch, from_entry))
  if from_entry == 0L {
    ignore(@store.clear_bisect_state(tx, repository_id, branch))
  }
  ignore(@store.poll_queue(tx, repository_id, branch))
}

///|
pub type MergeQueueItem = @v1.QueueItem

///|
pub async fn merge_queue_items(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser?,
  branch : String,
) -> Array[MergeQueueItem] {
  @repository.require_repository_read(pool, actor, scope)
  guard !branch.is_empty() &&
    !branch.contains_char('\u{0}') &&
    branch.length() <= 200 else {
    raise @domain.BadRequest(message="invalid merge queue branch")
  }
  let items = pool.with_read_snapshot(tx => {
    @store.queue_items(tx, scope.id, branch)
  })
  @repository.require_repository_read(pool, actor, scope)
  items
}

///|
async fn remove_queue_entry(
  pool : @database.Database,
  mr : MergeRequest,
  entry : Int64,
  actor : @domain.UserId,
  reason : String,
  dequeued~ : Bool = false,
) -> Unit {
  pool.with_transaction(tx => {
    withdraw_queue_entry(tx, mr, entry, actor, reason, dequeued~)
  })
}

///|
async fn withdraw_queue_entry(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  entry : Int64,
  actor : @domain.UserId,
  reason : String,
  dequeued~ : Bool,
  stale_reviews~ : Bool = false,
) -> Unit {
  let queue_target = @store.entry_queue_target(tx, entry).unwrap_or(mr.target)
  let dependents = @store.stack_dependent_entries(tx, entry)
  if !dequeued {
    ignore(@store.fail_group(tx, reason, entry))
  }
  ignore(@store.clear_batch(tx, entry))
  invalidate_queue_groups(tx, mr.repository_id, queue_target, from_entry=entry)
  let changed = @store.deactivate(tx, entry)
  if changed == 1 {
    ignore(@store.fail_queued_job(tx, reason, mr.id))
    if stale_reviews {
      ignore(@store.dismiss_approvals(tx, mr.id, "review range changed"))
    }
    ignore(@store.poll_merge(tx, mr.id, stale_reviews))
    merge_activity(
      tx,
      mr,
      Some(actor),
      if dequeued {
        "merge_dequeued"
      } else {
        "merge_failed"
      },
      body=reason,
    )
  }
  // Cascade eviction to all upper stacked entries sharing the same stack root.
  let cascade_reason = "Lower stacked pull request !\{mr.number} was removed from the merge queue: \{reason}"
  for dep in dependents {
    if !dequeued {
      ignore(@store.fail_group(tx, cascade_reason, dep.entry_id))
    }
    ignore(@store.clear_batch(tx, dep.entry_id))
    let dep_changed = @store.deactivate(tx, dep.entry_id)
    if dep_changed == 1 {
      ignore(@store.fail_queued_job(tx, cascade_reason, dep.merge_request_id))
      ignore(@store.poll_merge(tx, dep.merge_request_id, false))
      let dep_mr = @store.lock_merge(tx, mr.repository_id, dep.merge_request_id)
      merge_activity(
        tx,
        dep_mr,
        Some(actor),
        if dequeued {
          "merge_dequeued"
        } else {
          "merge_failed"
        },
        body=cascade_reason,
      )
    }
  }
}

///|
// Called with the repository write lock, as with enqueue and direct merge.
pub async fn dequeue_merge(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  number : Int64,
  entry : Int64,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  let mr = require_merge_request(pool, scope, number)
  guard actor.id == mr.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a repository manager may remove this request",
    )
  }
  // Resolve an interrupted batch before acting on a stale browser/API entry.
  ignore(recover_queue_batch(pool, scope, git_dir, mr.target))
  let live = @store.active_entry(pool, mr.id, entry) is Some(_)
  guard live else {
    raise @domain.StaleVersion(
      message="the merge queue entry changed; reload the request",
    )
  }
  remove_queue_entry(
    pool,
    mr,
    entry,
    actor.id,
    "Removed from the merge queue.",
    dequeued=true,
  )
}

///|
async fn queue_execution_approved(
  reader : @database.DbReadSnapshot,
  team : Int64,
  mr : MergeRequest,
  source : String,
) -> Bool {
  @store.approved_source(reader, team, mr.id, mr.check_generation, source)
  is Some(_)
}
