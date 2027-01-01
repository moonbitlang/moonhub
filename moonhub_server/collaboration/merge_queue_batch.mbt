///|
#derive(ToJson, FromJson)
priv struct BatchMember {
  entry_id : Int64
  sha : String
  source_sha : String
}

///|
fn encode_batch_members(members : Array[BatchMember]) -> String {
  ToJson::to_json(members).stringify()
}

///|
fn decode_batch_members(raw : String?) -> Array[BatchMember]? {
  guard raw is Some(text) && !text.is_empty() else { return None }
  let parsed = @json.parse(text) catch { _ => return None }
  let decoded : Array[BatchMember] = @json.from_json(parsed) catch {
    _ => return None
  }
  Some(decoded)
}

///|
fn max_bisect_rounds(maximum_batch : Int64) -> Int32 {
  let mut cap = 1L
  let mut rounds = 0
  while cap < maximum_batch {
    cap = cap * 2L
    rounds += 1
  }
  rounds + 1
}

///|
// Compute the tree applying ONLY a stacked MR's net changes (relative to its
// stacked parent commit `mr.target_sha`) onto `parent`. Works identically for
// merge, squash, and rebase queue methods without duplicating lower-layer edits.
async fn stacked_net_tree(
  dir : String,
  parent : String,
  source_sha : String,
  stack_parent_sha : String,
) -> String {
  let (code, output) = @gitops.merge_git_command(dir, [
    "merge-tree",
    "--write-tree",
    "--merge-base=" + stack_parent_sha,
    parent,
    source_sha,
  ])
  if code == 1 {
    raise @domain.BadRequest(
      message="branches have conflicts; resolve them locally and push the source branch",
    )
  }
  let tree = output.trim().to_owned()
  guard code == 0 && @gitops.valid_commit_sha(tree) else {
    raise @domain.BadRequest(
      message="Could not compute stacked merge candidate tree.",
    )
  }
  tree
}

///|
async fn queue_stacked_candidate_commit(
  dir : String,
  mr : MergeRequest,
  parent : String,
  source_sha : String,
  actor : @domain.CurrentUser,
  merge_method : String,
  queue_target : String,
  base_revision : MergeRevision,
  exclusions : Array[String]?,
) -> String {
  if mr.target == queue_target {
    return queue_candidate_commit(
      dir, mr, base_revision, actor, merge_method, exclusions,
    )
  }
  guard mr.target_sha is Some(stack_parent_sha) &&
    @gitops.valid_commit_sha(stack_parent_sha) else {
    raise @domain.BadRequest(
      message="Stacked merge request is missing its parent branch comparison.",
    )
  }
  let tree = stacked_net_tree(dir, parent, source_sha, stack_parent_sha)
  let committer = account_git_identity(actor.id, actor.name_key)
  let author = account_git_identity(mr.author_id, mr.author_name_key)
  if merge_method == "merge" {
    let revision : MergeRevision = {
      ..base_revision,
      target_sha: parent,
      source_sha,
      merge_tree: tree,
    }
    return prepare_merge_commit(dir, mr, revision, actor)
  }
  let message = "\{mr.title} (!\{mr.number})\n\nMerged by \{actor.name_key}.\n"
  @gitops.create_commit(
    dir,
    tree~,
    parents=[parent],
    message~,
    author~,
    committer~,
    failure_message="Could not create a stacked queue candidate.",
  )
}

///|
// Atomically enqueue a linear stack prefix `[MR1 -> base, ..., top_mr]` onto
// `base`'s merge queue. Every layer is validated against `base`'s branch rules
// (approvals, self-approval, non-deferred PR checks) and shares the root entry's
// `stack_root_entry_id` so lower-layer eviction cascades to upper layers.
pub async fn enqueue_merge_stack(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  top_number : Int64,
  observed_stack : Map[Int64, ObservedMerge],
  merge_token? : String,
  jump_queue~ : Bool = false,
  authorize_queue_checks~ : Bool = false,
) -> Array[MergeRequest] {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="team owner or admin required to merge")
  }
  let top_mr = require_merge_request(pool, scope, top_number)
  let stack = merge_stack(pool, scope, top_mr)
  guard !stack.has_cycle &&
    !stack.has_fork &&
    !stack.truncated &&
    stack.current_index >= 0 else {
    raise @domain.BadRequest(
      message="Stack has a cycle, fork, or exceeds the maximum depth of \{max_stack_depth}.",
    )
  }
  let prefix_items = stack.items[:stack.current_index + 1]
  guard !prefix_items.is_empty() else {
    raise @domain.BadRequest(message="Empty merge request stack.")
  }
  let base_target = prefix_items[0].target
  guard merge_queue_policy(pool, scope.id, base_target) is Some(_) else {
    raise @domain.BadRequest(
      message="The base branch '\{base_target}' does not have a merge queue enabled.",
    )
  }
  let required_approvals = required_merge_approvals(pool, scope, base_target)
  let mrs : Array[(MergeRequest, MergeRevision, ObservedMerge)] = []
  for item in prefix_items {
    let mr = require_merge_request(pool, scope, item.number)
    let observed = match observed_stack.get(mr.number) {
      Some(obs) => obs
      None =>
        raise @domain.BadRequest(
          message="Missing observed confirmation for stacked merge request !\{mr.number}.",
        )
    }
    observed.range.validate(mr, edit_version=observed.edit_version)
    verify_observed_refs(pool, git_dir, mr)
    require_mutable_merge(mr)
    guard mr.status == "open" && !mr.draft else {
      raise @domain.BadRequest(
        message="Stacked merge request !\{mr.number} must be open and ready for review.",
      )
    }
    let revision = current_comparison(mr)
    guard revision.block_reason.is_empty() else {
      raise @domain.BadRequest(
        message="Stacked merge request !\{mr.number}: \{revision.block_reason}",
      )
    }
    let (approved, blocked) = merge_review_counts(pool, scope, mr)
    guard blocked == 0L else {
      raise @domain.BadRequest(
        message="Stacked merge request !\{mr.number} has requested changes.",
      )
    }
    guard approved >= required_approvals else {
      raise @domain.BadRequest(
        message="Stacked merge request !\{mr.number} requires \{required_approvals} approval(s) for '\{base_target}'.",
      )
    }
    // Enforce non-deferred PR checks on each layer.
    match merge_checks_readiness(pool, scope, mr) {
      Ready => ()
      Waiting(message~, ..) | Blocked(message~, ..) =>
        raise @domain.BadRequest(
          message="Stacked merge request !\{mr.number}: \{message}",
        )
    }
    mrs.push((mr, revision, observed))
  }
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
    guard @store.queue_enabled(tx, scope.id, base_target) is Some(_) else {
      raise @domain.BadRequest(
        message="The base branch '\{base_target}' does not have a merge queue enabled.",
      )
    }
    let priority : Int64 = if jump_queue {
      @store.priority(tx, scope.id, base_target) - 1L
    } else {
      0L
    }
    let mut root_entry_id : Int64? = None
    for tuple in mrs {
      let (mr, revision, observed) = tuple
      let live = @store.lock_merge(tx, scope.id, mr.id)
      observed.range.validate(
        live,
        edit_version=observed.edit_version,
        target_sha=revision.target_sha,
      )
      require_mutable_merge(live)
      let changed = @store.enqueue_job(tx, live, actor.id)
      guard changed == 1 else {
        raise @domain.BadRequest(
          message="a merge is already in progress for !\{live.number}",
        )
      }
      prepare_merge_checks_tx(
        tx,
        scope,
        git_dir,
        live,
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
        live,
        revision.source_sha,
      ) else {
        raise @domain.Forbidden(
          message="Workflow execution for !\{live.number} must be approved by a manager before joining the merge queue.",
        )
      }
      let entry_id = @store.enqueue_stacked_merge(
        tx,
        live.id,
        priority,
        base_target,
        root_entry_id,
      )
      if root_entry_id is None {
        root_entry_id = Some(entry_id)
        ignore(@store.set_entry_stack_root(tx, entry_id, entry_id))
      }
      merge_activity(
        tx,
        live,
        Some(actor.id),
        "merge_queued",
        body="Queued as part of stack onto `\{base_target}`.",
      )
    }
    if jump_queue {
      invalidate_queue_groups(tx, scope.id, base_target)
    } else {
      ignore(@store.poll_queue(tx, scope.id, base_target))
    }
  })
  wake_merge_worker()
  mrs.map(tuple => tuple.0)
}

///|
priv struct ValidatedQueueEntry {
  entry : @store.BatchEntry
  mr : MergeRequest
  actor : @domain.CurrentUser
  revision : MergeRevision
}

///|
fn group_atomic_units(
  items : Array[ValidatedQueueEntry],
) -> Array[Array[ValidatedQueueEntry]] {
  let units : Array[Array[ValidatedQueueEntry]] = []
  let mut i = 0
  while i < items.length() {
    let first = items[i]
    match first.entry.stack_root_entry_id {
      Some(root) => {
        let unit : Array[ValidatedQueueEntry] = [first]
        i += 1
        while i < items.length() &&
              items[i].entry.stack_root_entry_id == Some(root) {
          unit.push(items[i])
          i += 1
        }
        units.push(unit)
      }
      None => {
        units.push([first])
        i += 1
      }
    }
  }
  units
}

///|
fn flatten_units(
  units : Array[Array[ValidatedQueueEntry]],
) -> Array[ValidatedQueueEntry] {
  let out : Array[ValidatedQueueEntry] = []
  for unit in units {
    for item in unit {
      out.push(item)
    }
  }
  out
}

///|
fn batch_members_match(
  members : Array[BatchMember],
  entries : Array[ValidatedQueueEntry],
) -> Bool {
  if members.length() != entries.length() {
    return false
  }
  for i, m in members {
    let e = entries[i]
    if m.entry_id != e.entry.id || m.source_sha != e.revision.source_sha {
      return false
    }
  }
  true
}

///|
async fn split_or_sequentialize_lane(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  branch : String,
  policy : MergeQueuePolicy,
  lane_units : Array[Array[ValidatedQueueEntry]],
  failed_group_id : Int64?,
  reason : String,
) -> Unit {
  let all_entries = flatten_units(lane_units)
  if lane_units.length() <= 1 {
    // Single atomic unit (either 1 PR or 1 indivisible stack): evict root entry
    // (which cascades eviction to upper stacked layers automatically).
    let root = all_entries[0]
    pool.with_transaction(tx => {
      if failed_group_id is Some(gid) {
        ignore(@store.fail_group_by_id(tx, reason, gid))
      }
      withdraw_queue_entry(
        tx,
        root.mr,
        root.entry.id,
        root.entry.actor_id,
        reason,
        dequeued=false,
      )
      ignore(@store.poll_queue(tx, scope.id, branch))
    })
    return
  }
  let max_rounds = max_bisect_rounds(policy.maximum_batch.0)
  let mut current_round = 0
  for item in all_entries {
    if item.entry.bisect_round > current_round {
      current_round = item.entry.bisect_round
    }
  }
  pool.with_transaction(tx => {
    if failed_group_id is Some(gid) {
      ignore(@store.fail_group_by_id(tx, reason, gid))
    }
    if current_round < max_rounds {
      let mid = lane_units.length() / 2
      let left_entries = flatten_units(lane_units[:mid].to_owned())
      let right_entries = flatten_units(lane_units[mid:].to_owned())
      let left_ids = left_entries.map(item => item.entry.id)
      let right_ids = right_entries.map(item => item.entry.id)
      let next_round = current_round + 1
      ignore(
        @store.set_bisect_group(
          tx,
          left_ids,
          Some(left_ids[0]),
          next_round,
          false,
        ),
      )
      ignore(
        @store.set_bisect_group(
          tx,
          right_ids,
          Some(right_ids[0]),
          next_round,
          false,
        ),
      )
    } else {
      // Bounded bisect round limit reached (e.g. cross-PR semantic conflict):
      // fall back to sequential 1-unit verification without infinite loops.
      let all_ids = all_entries.map(item => item.entry.id)
      ignore(@store.set_bisect_group(tx, all_ids, None, current_round, true))
    }
    ignore(@store.poll_queue(tx, scope.id, branch))
  })
}

///|
async fn prepare_batched_queue_group(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  branch : String,
  base : String,
  rule : @store.Rule,
  policy : MergeQueuePolicy,
  lane_entries : Array[ValidatedQueueEntry],
  comparisons : QueueComparisons,
  on_queue_group~ : () -> Unit = () => (),
) -> Unit {
  let mut parent = base
  let predecessors : Array[String] = []
  let members : Array[BatchMember] = []
  for item in lane_entries {
    let candidate = if item.mr.target == branch {
      match
        comparisons.eligible_parent(
          pool,
          dir,
          scope,
          rule,
          base,
          parent,
          item.mr,
          item.revision.source_sha,
          item.entry.id,
          item.entry.actor_id,
          queue_target=branch,
        ) {
        Some(rev) => rev
        None =>
          raise @domain.BadRequest(
            message="Pull request !\{item.mr.number} cannot be combined into this batch.",
          )
      }
    } else {
      // Stacked MR: apply net diff relative to its parent layer.
      item.revision
    }
    let exclusions = if policy.merge_method == "squash" &&
      item.mr.target == branch &&
      item.mr.target_sha is Some(original) &&
      base != original {
      @store.published_queue_sources(
        pool,
        item.mr.repository_id,
        branch,
        base,
        original,
      ).map(published => [..published, ..predecessors])
    } else {
      Some(predecessors)
    }
    let sha = queue_stacked_candidate_commit(
      dir,
      item.mr,
      parent,
      item.revision.source_sha,
      item.actor,
      policy.merge_method,
      branch,
      candidate,
      exclusions,
    )
    members.push({
      entry_id: item.entry.id,
      sha,
      source_sha: item.revision.source_sha,
    })
    predecessors.push(item.revision.source_sha)
    parent = sha
  }
  let tip = lane_entries[lane_entries.length() - 1]
  let tip_sha = members[members.length() - 1].sha
  let name = "refs/heads/gh-readonly-queue/\{branch}/batch-\{tip.mr.number}-\{tip_sha}-" +
    @identity.random_hex(8)
  let pin = "refs/moonhub/merge-queue/" +
    name.strip_prefix("refs/heads/").unwrap().to_owned()
  ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", pin, tip_sha]))
  errdefer (@async.protect_from_cancel(() => {
    ignore(
      @gitops.merge_git(dir, ["update-ref", "--no-deref", "-d", pin, tip_sha]),
    )
  }) catch {
    _ => println("merge queue pin cleanup failed for \{pin}")
  })
  ignore(
    @store.insert_group(
      pool,
      tip.entry.id,
      base,
      base,
      tip_sha,
      name,
      policy.timeout_minutes.0 * 60L,
      batch_members=Some(encode_batch_members(members)),
    ),
  )
  on_queue_group()
}

///|
async fn process_batched_merge_queue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  branch : String,
  base : String,
  rule : @store.Rule,
  policy : MergeQueuePolicy,
  entries : Array[@store.BatchEntry],
  requests : Array[MergeRequest],
  heads : Map[String, String],
  comparisons : QueueComparisons,
  on_queue_group~ : () -> Unit = () => (),
) -> Unit {
  guard !entries.is_empty() else { return }
  guard !base.is_empty() else {
    remove_queue_entry(
      pool,
      requests[0],
      entries[0].id,
      entries[0].actor_id,
      "The queue target branch is missing.",
    )
    return
  }

  // Step 1: Validate all fetched entries. Invalid entries are evicted cleanly
  // (with stack eviction cascading automatically via withdraw_queue_entry).
  let validated : Array[ValidatedQueueEntry] = []
  for i, entry in entries {
    let mr = requests[i]
    try {
      let (actor, revision) = validate_queue_entry(
        pool,
        scope,
        mr,
        entry.actor_id,
        entry,
        heads.get(mr.source),
      )
      // Verify live review requirements against the queue target branch rule.
      let (approved, blocked) = merge_review_counts(pool, scope, mr)
      let required = if rule.require_last_push_approval {
        1L
      } else {
        rule.required_approvals
      }
      if approved < required || blocked > 0L {
        remove_queue_entry(
          pool,
          mr,
          entry.id,
          entry.actor_id,
          "The queued pull request no longer meets the review requirements.",
        )
        return
      }
      validated.push({ entry, mr, actor, revision, })
    } catch {
      @domain.Forbidden(message~)
      | @domain.Unauthorized(message~)
      | @domain.NotFound(message~)
      | @domain.BadRequest(message~)
      | @domain.StaleVersion(message~) => {
        remove_queue_entry(pool, mr, entry.id, entry.actor_id, message)
        return
      }
      err => raise err
    }
  }
  guard !validated.is_empty() else { return }

  // Step 2: Group into indivisible atomic units (standalone PRs or stacks).
  let units = group_atomic_units(validated)
  guard !units.is_empty() else { return }

  // Step 3: Partition leading units into active lanes.
  let lanes : Array[Array[Array[ValidatedQueueEntry]]] = []
  if units[0][0].entry.bisect_group_id is Some(_) {
    let mut idx = 0
    while idx < units.length() &&
          lanes.length().to_int64() < policy.build_concurrency.0 {
      match units[idx][0].entry.bisect_group_id {
        Some(gid) => {
          let lane : Array[Array[ValidatedQueueEntry]] = []
          while idx < units.length() &&
                units[idx][0].entry.bisect_group_id == Some(gid) {
            lane.push(units[idx])
            idx += 1
          }
          lanes.push(lane)
        }
        None => break
      }
    }
  } else if units[0][0].entry.bisect_sequential {
    // Sequential fallback after bounded bisect rounds: test 1 atomic unit at a time.
    lanes.push([units[0]])
  } else {
    // Normal batched mode: pack up to maximum_batch entries (never splitting a stack).
    let lane : Array[Array[ValidatedQueueEntry]] = []
    let mut count = 0L
    for unit in units {
      let unit_len = unit.length().to_int64()
      if !lane.is_empty() && count + unit_len > policy.maximum_batch.0 {
        break
      }
      lane.push(unit)
      count += unit_len
    }
    // If a prefix of this lane already has a live batch group checking against
    // the same base SHA, keep checking that prefix rather than abandoning it
    // (and leaking its group/CI run) whenever a trailing PR enters the queue.
    let mut selected_lane = lane
    let prefix_units : Array[Array[ValidatedQueueEntry]] = []
    for unit in lane {
      prefix_units.push(unit)
      if prefix_units.length() == lane.length() {
        break
      }
      let prefix_entries = flatten_units(prefix_units)
      let prefix_tip = prefix_entries[prefix_entries.length() - 1]
      if @store.queue_group(pool, prefix_tip.entry.id) is Some(existing) &&
        existing.base_sha == base &&
        existing.parent_sha == base &&
        decode_batch_members(existing.batch_members) is Some(members) &&
        batch_members_match(members, prefix_entries) {
        selected_lane = prefix_units.copy()
        break
      }
    }
    lanes.push(selected_lane)
  }

  // Step 4: Evaluate or start 1 merge_group CI per lane.
  let mut building = 0L
  for lane_index, lane_units in lanes {
    let lane_entries = flatten_units(lane_units)
    let first = lane_entries[0]
    let tip = lane_entries[lane_entries.length() - 1]
    let group = @store.queue_group(pool, tip.entry.id)
    let live_members = group.bind(g => {
      if g.base_sha == base && g.parent_sha == base {
        decode_batch_members(g.batch_members).filter(m => {
          batch_members_match(m, lane_entries)
        })
      } else {
        None
      }
    })
    match (group, live_members) {
      (Some(group), Some(members)) => {
        let readiness = queue_group_readiness(
          pool,
          tip.mr,
          group,
          queue_target=branch,
        )
        match readiness {
          Waiting(..) => building += 1L
          Ready =>
            if lane_index == 0 {
              // Head batch passed! Publish all entries in this batch atomically!
              let batch_merges : Array[QueueMerge] = []
              for i, item in lane_entries {
                batch_merges.push({
                  mr: item.mr,
                  actor: item.entry.actor_id,
                  group: group.id,
                  entry: item.entry.id,
                  job_id: item.entry.job_id,
                  sha: members[i].sha,
                  source_sha: members[i].source_sha,
                })
              }
              publish_queue_batch(
                pool,
                scope,
                dir,
                branch,
                base,
                batch_merges,
                comparisons~,
              )
              if lane_entries.length() < entries.length() {
                ignore(@store.poll_queue_db(pool, scope.id, branch))
              }
              return
            }
          Blocked(message~, ..) => {
            split_or_sequentialize_lane(
              pool,
              scope,
              branch,
              policy,
              lane_units,
              Some(group.id),
              message,
            )
            return
          }
        }
      }
      _ => {
        // Respect minimum_batch / batch_wait_minutes before building an
        // un-bisected batch that hasn't filled yet.
        let is_bisect_or_seq = first.entry.bisect_group_id is Some(_) ||
          first.entry.bisect_sequential
        if !is_bisect_or_seq &&
          lane_entries.length().to_int64() < policy.minimum_batch.0 {
          let waited = @store.entry_wait_done(
            pool,
            first.entry.id,
            policy.batch_wait_minutes.0 * 60L,
          )
          if !waited {
            return
          }
        }
        if building >= policy.build_concurrency.0 {
          break
        }
        pool.with_transaction(tx => {
          if group is Some(stale) {
            ignore(@store.obsolete_group_by_id(tx, stale.id))
          }
          for item in lane_entries {
            ignore(@store.obsolete_entry_groups(tx, item.entry.id))
          }
        })
        try {
          prepare_batched_queue_group(
            pool,
            scope,
            dir,
            branch,
            base,
            rule,
            policy,
            lane_entries,
            comparisons,
            on_queue_group~,
          )
          building += 1L
        } catch {
          @domain.BadRequest(message~)
          | @domain.StaleVersion(message~)
          | @gitops.Failure(message~) => {
            split_or_sequentialize_lane(
              pool,
              scope,
              branch,
              policy,
              lane_units,
              None,
              message,
            )
            return
          }
          err => raise err
        }
      }
    }
  }
}
