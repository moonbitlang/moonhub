///|
priv struct ComparisonInput {
  mr : MergeRequest
  source_sha : String
  target_sha : String
  previous : MergeRevision?
}

///|
fn ComparisonInput::same_revision(self : ComparisonInput) -> Bool {
  self.previous is Some(revision) &&
  revision.source_sha == self.source_sha &&
  revision.target_sha == self.target_sha &&
  revision.target_branch == self.mr.target
}

///|
fn comparison_branches(requests : Array[MergeRequest]) -> Array[String] {
  let branches : Array[String] = []
  for mr in requests {
    if !branches.contains(mr.source) {
      branches.push(mr.source)
    }
    if !branches.contains(mr.target) {
      branches.push(mr.target)
    }
  }
  branches
}

///|
async fn finish_comparison(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  state : String,
) -> Unit {
  // Even an unchanged tip can follow a sequence of superseding pushes.
  if mr.head_sha is Some(_) && state == "current" {
    carry_forward_approvals(tx, mr)
    ignore(
      @store.dismiss_approvals(
        tx,
        mr.id,
        "review range changed",
        only_stale=true,
      ),
    )
  }
  ignore(@store.finish_comparison(tx, mr.comparison_requested, state, mr.id))
}

///|
async fn retry_comparison(
  tx : @database.DbTransaction,
  mr : MergeRequest,
) -> Unit {
  ignore(@store.retry_comparison(tx, mr.id, mr.comparison_requested))
}

///|
async fn remove_comparison_refs(
  pool : @database.Database,
  dir : String,
  ids : Array[Int64],
) -> Unit {
  if ids.is_empty() {
    return
  }
  let commands = StringBuilder()
  for id in ids {
    commands.write_string(
      "delete refs/moonhub/comparisons/\{id}/source\ndelete refs/moonhub/comparisons/\{id}/target\n",
    )
  }
  ignore(
    @gitops.merge_git(
      dir,
      ["update-ref", "--no-deref", "--stdin"],
      input=commands.to_string(),
    ),
  )
  pool.with_transaction(tx => {
    for id in ids {
      ignore(@store.delete_work(tx, id))
    }
  })
}

///|
async fn capture_comparisons(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
) -> Array[ComparisonInput] {
  @repository.recover_publication_locked(pool, scope, dir)
  @repository.recover_comparison_refs_locked(pool, scope)
  let abandoned : Array[Int64] = @store.comparison_work(pool, scope.id).map(row => {
    row.merge_request_id
  })
  remove_comparison_refs(pool, dir, abandoned)
  let requests = @store.due_comparisons(pool, scope.id)
  if requests.is_empty() {
    return []
  }
  pool.with_transaction(tx => {
    for mr in requests {
      ignore(@store.delay_comparison(tx, mr.id))
    }
  })
  let heads = @gitops.branch_shas(dir, comparison_branches(requests))
  let inputs : Array[ComparisonInput] = [
    for mr in requests => {
      {
        mr,
        source_sha: heads.get(mr.source).unwrap_or(""),
        target_sha: heads.get(mr.target).unwrap_or(""),
        previous: if mr.head_sha is Some(_) {
          Some(current_comparison(mr))
        } else {
          None
        },
      }
    }
  ]
  let pinned = inputs.filter(input => {
    !input.source_sha.is_empty() &&
    !input.target_sha.is_empty() &&
    !input.same_revision()
  })
  if !pinned.is_empty() {
    pool.with_transaction(tx => {
      for input in pinned {
        ignore(@store.insert_work(tx, input.mr.id, scope.id))
      }
    })
    let commands = StringBuilder()
    for input in pinned {
      let id = input.mr.id
      commands.write_string(
        "create refs/moonhub/comparisons/\{id}/source \{input.source_sha}\ncreate refs/moonhub/comparisons/\{id}/target \{input.target_sha}\n",
      )
    }
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--no-deref", "--stdin"],
        input=commands.to_string(),
      ),
    )
  }
  inputs
}

///|
async fn compare_input(
  dir : String,
  input : ComparisonInput,
) -> (String, MergeRevision?) {
  if input.source_sha.is_empty() || input.target_sha.is_empty() {
    return ("branches_unavailable", None)
  }
  if input.same_revision() {
    return ("current", None)
  }
  try {
    let base = @gitops.compare_commits(
      dir,
      input.source_sha,
      input.target_sha,
      input.mr.target,
    )
    ("current", Some(calculate_comparison(dir, base)))
  } catch {
    @gitops.Failure(_) | @gitops.InternalFailure(_) =>
      ("comparison_unavailable", None)
    err => raise err
  }
}

///|
async fn publish_comparisons(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  results : Array[(ComparisonInput, String, MergeRevision?)],
  request_run_cancellation : async (@database.DbTransaction, Int64) -> Unit,
) -> Unit {
  @repository.require_current_scope(pool, scope)
  @repository.recover_publication_locked(pool, scope, dir)
  @repository.recover_comparison_refs_locked(pool, scope)
  let heads = @gitops.branch_shas(
    dir,
    comparison_branches(results.map(result => result.0.mr)),
  )
  for result in results {
    let (input, state, revision) = result
    let original = input.mr
    let mr = require_merge_request(pool, scope, original.number)
    if mr.status != "open" ||
      mr.job_status == "pending" ||
      mr.job_status == "running" ||
      mr.id != original.id ||
      !same_review_range(mr, original) ||
      mr.target_sha != original.target_sha ||
      mr.edit_version != original.edit_version ||
      mr.check_generation != original.check_generation ||
      mr.comparison_requested != original.comparison_requested ||
      mr.comparison_processed != original.comparison_processed ||
      heads.get(mr.source).unwrap_or("") != input.source_sha ||
      heads.get(mr.target).unwrap_or("") != input.target_sha {
      // The newer request can already be due. Only change its scheduling
      // cursor if this capture is still responsible for the retry delay.
      pool.with_transaction(tx => retry_comparison(tx, original))
      continue
    }
    with_comparison_change(
      pool,
      scope,
      dir,
      mr,
      revision,
      remove_candidate=state != "current",
      (tx, _) => {
        // A restored branch can reuse the same SHA. Fence its old runs
        // before publishing either unavailability or recovery from it.
        if state != "current" || mr.comparison_state != "current" {
          ignore(@store.fail_checks(tx, mr.id))
          request_run_cancellation(tx, mr.id)
        }
        if revision is Some(revision) {
          publish_comparison_state(tx, mr, revision, input.previous)
        }
        finish_comparison(tx, mr, state)
      },
    )
  }
  let pinned = results.filter_map(result => {
    let (input, _, _) = result
    if !input.source_sha.is_empty() &&
      !input.target_sha.is_empty() &&
      !input.same_revision() {
      Some(input.mr.id)
    } else {
      None
    }
  })
  remove_comparison_refs(pool, dir, pinned)
}

///|
priv enum ComparisonOutcome {
  Processed
  Contended
  Idle
}

///|
async fn refresh_repository_comparisons(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  request_run_cancellation : async (@database.DbTransaction, Int64) -> Unit,
  compare~ : async (String, ComparisonInput) -> (String, MergeRevision?) = compare_input,
) -> ComparisonOutcome {
  guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
    return Idle
  }
  defer work.close()
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    return Idle
  }
  defer lifetime.close()
  let (dir, inputs) = {
    guard @repository.try_repository_write_lock(root, scope.repo)
      is Some(writer) else {
      return Contended
    }
    defer writer.close()
    @repository.require_current_scope(pool, scope)
    let dir = @repository.resolve_repository_dir(root, scope.repo)
    (dir, capture_comparisons(pool, scope, dir))
  }
  if inputs.is_empty() {
    return Idle
  }
  let results = []
  for input in inputs {
    let (state, revision) = compare(dir, input)
    results.push((input, state, revision))
  }
  guard @repository.try_repository_write_lock(root, scope.repo) is Some(writer) else {
    // The capture delay is for interrupted or failed Git work. A busy
    // publisher should be eligible again at the next queue poll.
    pool.with_transaction(tx => {
      for input in inputs {
        retry_comparison(tx, input.mr)
      }
    })
    return Contended
  }
  defer writer.close()
  publish_comparisons(pool, scope, dir, results, request_run_cancellation)
  Processed
}

///|
priv struct ComparisonRetry {
  delay : Int32
  deadline : Int64
}

///|
priv struct ComparisonSchedule {
  mut retries : Map[@domain.RepositoryId, ComparisonRetry]
}

///|
fn ComparisonSchedule::wait_ms(
  self : ComparisonSchedule,
  now : Int64,
  idle_wait_ms~ : Int32 = 1000,
) -> Int32 {
  let mut wait = idle_wait_ms.to_int64()
  for retry in self.retries.values() {
    wait = wait.min(retry.deadline - now)
  }
  wait.max(0L).to_int()
}

///|
// The background worker makes a full pass, even if the first repository
// always has another batch. One-shot callers still stop after one batch.
async fn scan_comparisons(
  pool : @database.Database,
  refresh : async (@repository.RepositoryScope) -> ComparisonOutcome,
  schedule? : ComparisonSchedule,
  now~ : () -> Int64 = @async.now,
) -> Bool {
  let next = Map([])
  let mut processed = false
  for after = 0L {
    let scopes = @store.comparison_scopes(pool, after)
    if scopes.is_empty() {
      break
    }
    for row in scopes {
      let previous = match schedule {
        Some(state) => state.retries.get(row.id)
        None => None
      }
      if previous is Some(retry) && retry.deadline > now() {
        next[row.id] = retry
        continue
      }
      let outcome = refresh({
        id: row.id,
        team_id: row.team_id,
        repo: { owner: row.owner, name: row.name, },
      }) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("merge comparison worker for repository \{row.id}: \{err}")
          Idle
        }
      }
      match outcome {
        Processed => {
          if schedule is None {
            return true
          }
          processed = true
        }
        Contended => {
          let delay = match previous {
            None => 50
            Some(retry) => (retry.delay * 2).min(1000)
          }
          next[row.id] = { delay, deadline: now() + delay.to_int64(), }
        }
        Idle => ()
      }
    }
    continue scopes[scopes.length() - 1].id.0
  }
  // Forget resolved contention and repositories no longer in the due set.
  if schedule is Some(state) {
    state.retries = next
  }
  processed
}

///|
pub async fn refresh_next_merge_request(
  pool : @database.Database,
  root : String,
  request_run_cancellation~ : async (@database.DbTransaction, Int64) -> Unit,
) -> Bool {
  scan_comparisons(pool, scope => {
    refresh_repository_comparisons(pool, root, scope, request_run_cancellation)
  })
}

///|
let merge_comparison_cond : @async.CondVar = @async.CondVar::Cond()

///|
let merge_comparison_generation : Ref[Int64] = Ref(0L)

///|
pub fn wake_merge_comparison_worker() -> Unit {
  merge_comparison_generation.val += 1L
  merge_comparison_cond.broadcast()
}

///|
pub fn start_merge_comparison_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
  request_run_cancellation~ : async (@database.DbTransaction, Int64) -> Unit,
  idle_wait_ms~ : Int32 = 1000,
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      let processed = remap_next_discussion(pool, root) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("merge discussion worker: \{err}")
          false
        }
      }
      if !processed {
        @async.sleep(1000)
      }
    }
  })
  group.spawn_bg(no_wait=true, () => {
    let schedule : ComparisonSchedule = { retries: Map([]), }
    for ;; {
      let seen = merge_comparison_generation.val
      let processed = scan_comparisons(pool, schedule~, scope => {
        refresh_repository_comparisons(
          pool, root, scope, request_run_cancellation,
        )
      }) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("merge comparison worker: \{err}")
          @async.sleep(1000)
          continue
        }
      }
      if !processed && seen == merge_comparison_generation.val {
        let wait_ms = schedule.wait_ms(@async.now(), idle_wait_ms~)
        if wait_ms > 0 {
          ignore(
            @async.with_timeout_opt(wait_ms, () => merge_comparison_cond.wait()),
          )
        }
      }
    }
  })
}
