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
        previous: if mr.version > 0L {
          Some(merge_revision(pool, mr))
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
    ("current", Some(calculate_merge_revision(dir, input.mr, base)))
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
  @repository.recover_comparison_refs_locked(pool, scope)
  let heads = @gitops.branch_shas(
    dir,
    comparison_branches(results.map(result => result.0.mr)),
  )
  let ready : Array[(ComparisonInput, MergeRequest, String, MergeRevision?)] = []
  let stale : Array[MergeRequest] = []
  for result in results {
    let (input, state, revision) = result
    let original = input.mr
    let mr = require_merge_request(pool, scope, original.number)
    if mr.status != "open" ||
      mr.job_status == "pending" ||
      mr.job_status == "running" ||
      mr.id != original.id ||
      mr.version != original.version ||
      mr.edit_version != original.edit_version ||
      mr.check_generation != original.check_generation ||
      mr.comparison_requested != original.comparison_requested ||
      mr.comparison_processed != original.comparison_processed ||
      heads.get(mr.source).unwrap_or("") != input.source_sha ||
      heads.get(mr.target).unwrap_or("") != input.target_sha {
      // The newer request can already be due. Only change its scheduling
      // cursor if this capture is still responsible for the retry delay.
      stale.push(original)
      continue
    }
    ready.push((input, mr, state, revision))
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
  let commands = StringBuilder()
  let verified : Set[String] = Set([])
  let verify_ref = (branch : String, sha : String) => {
    if !verified.contains(branch) {
      commands.write_string("verify refs/heads/\{branch} \{sha}\n")
      verified.insert(branch)
    }
  }
  for item in ready {
    let (_, mr, _, revision) = item
    if revision is Some(rev) {
      verify_ref(mr.source, rev.source_sha)
      verify_ref(rev.target_branch, rev.target_sha)
      commands.write_string(
        "update refs/moonhub/mr/\{mr.id}/\{rev.version}/source \{rev.source_sha}\nupdate refs/moonhub/mr/\{mr.id}/\{rev.version}/target \{rev.target_sha}\n",
      )
      if !rev.merge_tree.is_empty() {
        commands.write_string(
          "update refs/moonhub/mr/\{mr.id}/\{rev.version}/tree \{rev.merge_tree}\n",
        )
      }
    }
  }
  for id in pinned {
    commands.write_string(
      "delete refs/moonhub/comparisons/\{id}/source\ndelete refs/moonhub/comparisons/\{id}/target\n",
    )
  }
  let ref_ops = commands.to_string()
  if !ref_ops.is_empty() {
    ignore(
      @gitops.merge_git(
        dir,
        ["update-ref", "--no-deref", "--stdin"],
        input="start\n" + ref_ops + "prepare\ncommit\n",
      ),
    )
  }
  pool.with_transaction(tx => {
    @repository.require_current_scope_tx(tx, scope)
    for original in stale {
      retry_comparison(tx, original)
    }
    for item in ready {
      let (input, mr, state, revision) = item
      // A restored branch can reuse the same version. Fence its old runs
      // before publishing either unavailability or recovery from it.
      if state != "current" || mr.comparison_state != "current" {
        ignore(@store.fail_checks(tx, mr.id))
        request_run_cancellation(tx, mr.id)
      }
      if revision is Some(revision) {
        record_merge_revision(
          tx,
          mr,
          revision,
          input.previous is Some(previous) &&
          previous.source_sha != input.source_sha,
        )
      }
      finish_comparison(tx, mr, state)
    }
    for id in pinned {
      ignore(@store.delete_work(tx, id))
    }
  })
}

///|
async fn refresh_repository_comparisons(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  request_run_cancellation : async (@database.DbTransaction, Int64) -> Unit,
) -> MergeJobStep {
  guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
    return Busy
  }
  defer work.close()
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    return Busy
  }
  defer lifetime.close()
  let (dir, inputs) = {
    guard @repository.try_repository_write_lock(root, scope.repo)
      is Some(writer) else {
      return Busy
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
    let (state, revision) = compare_input(dir, input)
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
    return Busy
  }
  defer writer.close()
  publish_comparisons(pool, scope, dir, results, request_run_cancellation)
  Processed
}

///|
pub async fn refresh_next_merge_request(
  pool : @database.Database,
  root : String,
  request_run_cancellation~ : async (@database.DbTransaction, Int64) -> Unit,
) -> Bool {
  refresh_next_merge_request_step(pool, root, request_run_cancellation~)
  is Processed
}

///|
async fn refresh_next_merge_request_step(
  pool : @database.Database,
  root : String,
  request_run_cancellation~ : async (@database.DbTransaction, Int64) -> Unit,
) -> MergeJobStep {
  let mut saw_busy = false
  for after = 0L {
    let scopes = @store.comparison_scopes(pool, after).map(row => {
      (
        {
          id: row.id,
          team_id: row.team_id,
          repo: { owner: row.owner, name: row.name, },
        } : @repository.RepositoryScope)
    })
    if scopes.is_empty() {
      return if saw_busy { Busy } else { Idle }
    }
    for scope in scopes {
      let step = refresh_repository_comparisons(
        pool, root, scope, request_run_cancellation,
      ) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("merge comparison worker for repository \{scope.id}: \{err}")
          Idle
        }
      }
      match step {
        Processed => return Processed
        Busy => saw_busy = true
        Idle => ()
      }
    }
    continue scopes[scopes.length() - 1].id.0
  }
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
) -> Unit {
  spawn_wakeup_worker(
    group,
    merge_comparison_cond,
    merge_comparison_generation,
    () => {
      refresh_next_merge_request_step(pool, root, request_run_cancellation~) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("merge comparison worker: \{err}")
          Idle
        }
      }
    },
  )
}
