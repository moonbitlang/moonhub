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
  pool.with_client(client => {
    client.with_transaction(tx => {
      for id in ids {
        ignore(@store.delete_work(tx, id))
      }
    })
  })
}

///|
async fn capture_comparisons(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
) -> Array[ComparisonInput] {
  @repository.recover_comparison_refs_locked(pool, scope)
  let abandoned : Array[Int64] = pool.with_client(client => {
    @store.comparison_work(client, scope.id).map(row => row.merge_request_id)
  })
  remove_comparison_refs(pool, dir, abandoned)
  let requests = pool.with_client(client => {
    @store.due_comparisons(client, scope.id)
  })
  if requests.is_empty() {
    return []
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      for mr in requests {
        ignore(@store.delay_comparison(tx, mr.id))
      }
    })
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
    pool.with_client(client => {
      client.with_transaction(tx => {
        for input in pinned {
          ignore(@store.insert_work(tx, input.mr.id, scope.id))
        }
      })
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
      pool.with_client(client => {
        client.with_transaction(tx => retry_comparison(tx, original))
      })
      continue
    }
    if revision is Some(revision) {
      pin_merge_revision(dir, mr, revision)
    }
    pool.with_client(client => {
      client.with_transaction(tx => {
        @repository.require_current_scope_tx(tx, scope)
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
      })
    })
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
async fn refresh_repository_comparisons(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  request_run_cancellation : async (@database.DbTransaction, Int64) -> Unit,
) -> Bool {
  guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
    return false
  }
  defer work.close()
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    return false
  }
  defer lifetime.close()
  let (dir, inputs) = {
    guard @repository.try_repository_write_lock(root, scope.repo)
      is Some(writer) else {
      return false
    }
    defer writer.close()
    @repository.require_current_scope(pool, scope)
    let dir = @repository.resolve_repository_dir(root, scope.repo)
    (dir, capture_comparisons(pool, scope, dir))
  }
  if inputs.is_empty() {
    return false
  }
  let results = []
  for input in inputs {
    let (state, revision) = compare_input(dir, input)
    results.push((input, state, revision))
  }
  guard @repository.try_repository_write_lock(root, scope.repo) is Some(writer) else {
    // The capture delay is for interrupted or failed Git work. A busy
    // publisher should be eligible again at the next queue poll.
    pool.with_client(client => {
      client.with_transaction(tx => {
        for input in inputs {
          retry_comparison(tx, input.mr)
        }
      })
    })
    return false
  }
  defer writer.close()
  publish_comparisons(pool, scope, dir, results, request_run_cancellation)
  true
}

///|
pub async fn refresh_next_merge_request(
  pool : @database.Database,
  root : String,
  request_run_cancellation~ : async (@database.DbTransaction, Int64) -> Unit,
) -> Bool {
  for after = 0L {
    let scopes = pool.with_client(client => {
      @store.comparison_scopes(client, after).map(row => {
        (
          {
            id: row.id,
            team_id: row.team_id,
            repo: { owner: row.owner, name: row.name, },
          } : @repository.RepositoryScope)
      })
    })
    if scopes.is_empty() {
      return false
    }
    for scope in scopes {
      let processed = refresh_repository_comparisons(
        pool, root, scope, request_run_cancellation,
      ) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("merge comparison worker for repository \{scope.id}: \{err}")
          false
        }
      }
      if processed {
        return true
      }
    }
    continue scopes[scopes.length() - 1].id.0
  }
}

///|
pub fn start_merge_comparison_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
  request_run_cancellation~ : async (@database.DbTransaction, Int64) -> Unit,
) -> Unit {
  group.spawn_bg(no_wait=true, () => {
    for ;; {
      let processed = refresh_next_merge_request(
        pool,
        root,
        request_run_cancellation~,
      ) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("merge comparison worker: \{err}")
          false
        }
      }
      if !processed {
        @async.sleep(1000)
      }
    }
  })
}
