///|
async fn queue_candidate_commit(
  dir : String,
  mr : MergeRequest,
  revision : MergeRevision,
  actor : @domain.CurrentUser,
  merge_method : String,
  excluded_sources : Array[String]?,
) -> String {
  let source = revision.source_sha
  let parent = revision.target_sha
  let tree = @gitops.merged_tree(dir, revision)
  let revision = { ..revision, merge_tree: tree, }
  if merge_method == "merge" {
    return prepare_merge_commit(dir, mr, revision, actor)
  }
  let committer = account_git_identity(actor.id, actor.name_key)
  if merge_method == "rebase" {
    return rebase_queue_commits(dir, revision, tree, committer)
  }
  let author = account_git_identity(mr.author_id, mr.author_name_key)
  let message = squash_message(
    dir,
    "\{mr.title} (!\{mr.number})",
    mr.description,
    author.email,
    source,
    parent,
    excluded_sources,
  )
  @gitops.create_commit(
    dir,
    tree~,
    parents=[parent],
    message~,
    author~,
    committer~,
    failure_message="Could not create a squash candidate.",
  )
}

///|
priv struct ReplayCommit {
  parent : String
  author : @gitops.GitIdentity
  date : String
  message : String
}

///|
// Read the object itself: pretty formats can recode the author and message
// or append a newline. Only UTF-8 and canonical single-parent headers can
// round-trip through commit-tree. Never include commit data in diagnostics.
async fn read_replay_commit(dir : String, sha : String) -> ReplayCommit {
  let (status, raw) = @gitops.merge_git_command(
    dir,
    ["cat-file", "commit", sha],
    stdout_only=true,
    strict_utf8=true,
  )
  let invalid = @domain.BadRequest(
    message="Rebase requires a single parent and lossless UTF-8 author, date and message.",
  )
  guard status == 0 &&
    !raw.contains("\u0000") &&
    raw.split_once("\n\n") is Some((headers, message)) else {
    raise invalid
  }
  let mut parent = ""
  let mut author = ""
  for line in headers.split("\n") {
    if line.strip_prefix("parent ") is Some(value) {
      guard parent.is_empty() && @gitops.valid_commit_sha(value.to_owned()) else {
        raise invalid
      }
      parent = value.to_owned()
    } else if line.strip_prefix("author ") is Some(value) {
      guard author.is_empty() && value.length() <= 32768 else { raise invalid }
      author = value.to_owned()
    } else if line.strip_prefix("encoding ") is Some(value) {
      guard value.to_owned().to_lower() is ("utf-8" | "utf8") else {
        raise invalid
      }
    }
  }
  guard !parent.is_empty() &&
    author.split_once(" <") is Some((name, rest)) &&
    rest.split_once("> ") is Some((email, date)) else {
    raise invalid
  }
  {
    parent,
    author: { name: name.to_owned(), email: email.to_owned(), },
    date: date.to_owned(),
    message: message.to_owned(),
  }
}

///|
async fn rebase_queue_commits(
  dir : String,
  revision : MergeRevision,
  tree : String,
  committer : @gitops.GitIdentity,
) -> String {
  let (code, output) = @gitops.merge_git_command(
    dir,
    [
      "rev-list",
      "--reverse",
      "--topo-order",
      "--no-merges",
      "--max-count=101",
      revision.base_sha + ".." + revision.source_sha,
    ],
    stdout_only=true,
    strict_utf8=true,
  )
  let commits = @domain.split_lines(output)
  guard code == 0 &&
    !commits.is_empty() &&
    commits.length() <= 100 &&
    commits.iter().all(@gitops.valid_commit_sha) else {
    raise @domain.BadRequest(
      message="Merge queue rebase requires 1 to 100 commits.",
    )
  }
  let mut parent = revision.target_sha
  for commit in commits {
    let original = read_replay_commit(dir, commit)
    let (status, output) = @gitops.merge_git_command(dir, [
      "merge-tree",
      "--write-tree",
      "--merge-base=" + original.parent,
      parent,
      commit,
    ])
    if status == 1 {
      raise @domain.BadRequest(
        message="Could not replay a commit without conflicts.",
      )
    }
    let next_tree = output.trim().to_owned()
    guard status == 0 && @gitops.valid_commit_sha(next_tree) else {
      raise @domain.BadRequest(message="Git failed to replay a commit.")
    }
    parent = @gitops.create_commit(
      dir,
      tree=next_tree,
      parents=[parent],
      message=original.message,
      author=original.author,
      author_date="@" + original.date,
      committer~,
      failure_message="Could not write the rebased commit.",
    )
    let replay = read_replay_commit(dir, parent)
    guard replay.author == original.author &&
      replay.date == original.date &&
      replay.message == original.message else {
      raise @domain.BadRequest(
        message="Rebase would change the author, date or message.",
      )
    }
  }
  let actual = @gitops.merge_git(dir, ["rev-parse", parent + "^{tree}"])
  guard actual.trim() == tree else {
    raise @domain.BadRequest(
      message="Rebase would produce a different tree from the merge.",
    )
  }
  parent
}

///|
async fn prepare_queue_group(
  pool : @database.Database,
  dir : String,
  mr : MergeRequest,
  entry : Int64,
  base : String,
  revision : MergeRevision,
  predecessors : Array[String],
  actor : @domain.CurrentUser,
  policy : MergeQueuePolicy,
  queue_target~ : String = mr.target,
  parent_override? : String,
  on_queue_group~ : () -> Unit = () => (),
) -> Unit {
  let parent = parent_override.unwrap_or(revision.target_sha)
  let exclusions = if policy.merge_method == "squash" &&
    mr.target == queue_target &&
    mr.target_sha is Some(original) &&
    base != original {
    @store.published_queue_sources(
      pool,
      mr.repository_id,
      queue_target,
      base,
      original,
    ).map(published => [..published, ..predecessors])
  } else {
    Some(predecessors)
  }
  let sha = queue_stacked_candidate_commit(
    dir,
    mr,
    parent,
    revision.source_sha,
    actor,
    policy.merge_method,
    queue_target,
    revision,
    exclusions,
  )
  let name = "refs/heads/gh-readonly-queue/\{queue_target}/pr-\{mr.number}-\{sha}-" +
    @identity.random_hex(8)
  let pin = "refs/moonhub/merge-queue/" +
    name.strip_prefix("refs/heads/").unwrap().to_owned()
  ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", pin, sha]))
  errdefer (@async.protect_from_cancel(() => {
    ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", "-d", pin, sha]))
  }) catch {
    _ => println("merge queue pin cleanup failed for \{pin}")
  })
  ignore(
    @store.insert_group(
      pool,
      entry,
      base,
      parent,
      sha,
      name,
      policy.timeout_minutes.0 * 60L,
    ),
  )
  on_queue_group()
}

///|
async fn queue_group_readiness(
  pool : @database.Database,
  mr : MergeRequest,
  group : @store.QueueGroup,
  queue_target~ : String = mr.target,
) -> MergeReadiness {
  let state : String = group.state
  let group_id : Int64 = group.id
  let sha : String = group.head_sha
  let expired : Bool = group.expired
  let deadline_ms = (group.deadline : Int64) * 1000L
  let mut waiting : MergeReadiness = if state == "pending" {
    Waiting(code="checks_pending", message="Discovering merge group workflows.")
  } else {
    Ready
  }
  for rule in @store.queue_checks(pool, mr.repository_id, queue_target) {
    let result : MergeReadiness = match rule {
      Status(app_slug, context) =>
        external_status_readiness_for_sha(
          pool,
          mr.repository_id,
          app_slug,
          context,
          sha,
          deadline_ms~,
        )
      _ => {
        let (path, kind, name) = rule.parts()
        let run = @store.candidate_run(
          pool,
          group_id,
          path,
          sha,
          mr.repository_id,
        )
        match run {
          None if state == "pending" =>
            Waiting(code="checks_pending", message="Discovering " + path)
          None => {
            let diagnostic : String = group.last_error
            let detail = if diagnostic.is_empty() {
              ""
            } else {
              " " + diagnostic
            }
            Blocked(
              code="checks_failed",
              message="Required merge_group workflow did not run: " +
                path +
                "." +
                detail,
            )
          }
          Some(run) if kind.is_empty() =>
            if (run.conclusion : String?) == Some("success") &&
              (run.state : String) == "completed" {
              let finished : Int64? = run.finished_at_ms
              if finished is Some(time) && time >= deadline_ms {
                Blocked(
                  code="checks_failed",
                  message="Merge group required checks timed out.",
                )
              } else {
                Ready
              }
            } else {
              incomplete_required_check(
                run.state,
                "Required merge group check did not pass: " + path,
              )
            }
          Some(_) =>
            named_result_readiness(
              pool,
              mr.repository_id,
              run,
              kind,
              name,
              path + " :: " + kind + " :: " + name,
              deadline_ms~,
            )
        }
      }
    }
    match result {
      Blocked(..) => return result
      Waiting(..) if waiting is Ready => waiting = result
      _ => ()
    }
  }
  if expired && waiting is Waiting(..) {
    Blocked(
      code="checks_failed",
      message="Merge group required checks timed out.",
    )
  } else {
    waiting
  }
}

///|
async fn validate_queue_entry(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  entry : @store.BatchEntry,
  source : String?,
) -> (@domain.CurrentUser, MergeRevision) {
  let actor = validate_merging_actor(pool, scope, actor_id)
  guard mr.status == "open" &&
    !mr.draft &&
    entry.push_current &&
    mr.head_sha == Some(entry.expected_head_sha) &&
    mr.target == entry.expected_target_branch &&
    mr.edit_version.0 == entry.expected_edit_version else {
    raise @domain.StaleVersion(
      message="The queued pull request changed. Review it and enqueue it again.",
    )
  }
  let revision = current_comparison(mr)
  guard source == Some(revision.source_sha) &&
    revision.target_branch == mr.target else {
    raise @domain.StaleVersion(
      message="The queued source branch changed. Review it and enqueue it again.",
    )
  }
  let execution_approved = pool.with_read_snapshot(reader => {
    queue_execution_approved(reader, scope.team_id, mr, revision.source_sha)
  })
  guard execution_approved else {
    raise @domain.Forbidden(
      message="Approval to run workflows for the queued source is no longer valid.",
    )
  }
  (actor, revision)
}

///|
priv struct QueueMerge {
  mr : MergeRequest
  actor : @domain.UserId
  group : Int64
  entry : Int64
  job_id : Int64
  sha : String
  source_sha : String
}

///|
async fn finish_queue_batch(
  pool : @database.Database,
  completed : Array[(MergeRequest, @domain.UserId, String)],
  base : String,
  published_target? : String,
) -> Unit {
  pool.with_transaction(tx => {
    for index, item in completed {
      let (mr, actor, sha) = item
      finish_merge_in_transaction(
        tx,
        mr,
        actor,
        sha,
        from_queue=true,
        batch_base=if index + 1 == completed.length() {
          Some(base)
        } else {
          None
        },
        published_target=published_target.unwrap_or(mr.target),
      )
    }
  })
  wake_merge_comparison_worker()
}

///|
async fn recover_queue_batch(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  branch : String,
) -> Bool {
  let recovery = @store.recovery_entries(pool, scope.id, branch)
  guard !recovery.is_empty() else { return false }
  let completed : Array[(MergeRequest, @domain.UserId, String)] = []
  let base : String = recovery[0].batch_base_sha
  for row in recovery {
    let mr = require_merge_request(pool, scope, row.number)
    let result : String = row.result_sha
    let (code, output) = @gitops.merge_git_command(dir, [
      "rev-parse",
      "--verify",
      "--quiet",
      "refs/moonhub/merges/\{mr.id}",
    ])
    if code == 1 {
      continue
    }
    guard code == 0 &&
      @gitops.valid_commit_sha(result) &&
      output.trim() == result &&
      (row.batch_base_sha : String) == base else {
      raise @domain.BadRequest(
        message="Merge queue recovery receipt does not match its saved batch.",
      )
    }
    completed.push((mr, row.actor_id, result))
  }
  if completed.is_empty() {
    // Git did not commit the ref transaction. Clear the intent before a new
    // batch is selected so an interrupted attempt cannot affect its ordering.
    pool.with_transaction(tx => {
      for row in recovery {
        let id : Int64 = row.id
        ignore(@store.reset_batch(tx, id))
        ignore(@store.reset_job(tx, id))
      }
    })
    return false
  }
  guard completed.length() == recovery.length() else {
    raise @domain.BadRequest(
      message="Merge queue recovery found an incomplete Git transaction.",
    )
  }
  finish_queue_batch(pool, completed, base)
  true
}

///|
// One repository and target branch per pass. Only cache immutable object
// pairs, never branch tips or the result of a policy decision.
priv struct QueueComparisons {
  revisions : Map[(String, String), MergeRevision?]
  hashes : Map[(String, String), String?]
}

///|
async fn QueueComparisons::compare(
  self : QueueComparisons,
  dir : String,
  source : String,
  target : String,
  branch : String,
) -> MergeRevision? {
  let key = (source, target)
  if self.revisions.get(key) is Some(saved) {
    return saved
  }
  let revision = @gitops.compare_if_unique(dir, source, target, branch)
  self.revisions[key] = revision
  revision
}

///|
async fn QueueComparisons::matches_review(
  self : QueueComparisons,
  dir : String,
  mr : MergeRequest,
  revision : MergeRevision,
) -> Bool {
  if mr.merge_base_sha == Some(revision.base_sha) {
    return true
  }
  guard mr.review_diff_hash is Some(expected) else { return false }
  let key = (revision.base_sha, revision.source_sha)
  if self.hashes.get(key) is Some(hash) {
    return hash == Some(expected)
  }
  let hash = @gitops.review_diff_hash(dir, revision, retry_errors=true)
  self.hashes[key] = hash
  hash == Some(expected)
}

///|
// Resolve the real target first. Only it can invalidate an approval or
// violate Strict. A speculative parent can only pause the suffix.
async fn QueueComparisons::eligible_parent(
  self : QueueComparisons,
  pool : @database.Database,
  dir : String,
  scope : @repository.RepositoryScope,
  rule : @store.Rule,
  base : String,
  parent : String,
  mr : MergeRequest,
  source : String,
  entry : Int64,
  actor : @domain.UserId,
  queue_target~ : String = mr.target,
) -> MergeRevision? {
  let (approved, blocked) = merge_review_counts(pool, scope, mr)
  let required = if rule.require_last_push_approval {
    1L
  } else {
    rule.required_approvals
  }
  if approved < required || blocked > 0L {
    remove_queue_entry(
      pool, mr, entry, actor, "The queued pull request no longer meets the review requirements.",
    )
    return None
  }
  // Stacked entries compare against their parent stack layer rather than base.
  if mr.target != queue_target {
    return Some(current_comparison(mr))
  }
  let check_reviews = rule.dismiss_stale_approvals && approved > 0L
  if check_reviews || rule.check_policy == "strict" {
    let actual = self.compare(dir, source, base, mr.target)
    if check_reviews &&
      !(actual is Some(revision) && self.matches_review(dir, mr, revision)) {
      pool.with_transaction(tx => {
        withdraw_queue_entry(
          tx,
          mr,
          entry,
          actor,
          "The reviewed changes differ on the latest target. Review and enqueue again.",
          dequeued=false,
          stale_reviews=true,
        )
      })
      return None
    }
    if rule.check_policy == "strict" &&
      !(actual is Some(revision) && revision.base_sha == base) {
      remove_queue_entry(
        pool, mr, entry, actor, "Update the source branch with the latest target and enqueue the pull request again.",
      )
      return None
    }
  }
  let candidate = self.compare(dir, source, parent, mr.target)
  guard candidate is Some(revision) else {
    if parent == base {
      remove_queue_entry(
        pool, mr, entry, actor, "The source and target need exactly one merge base.",
      )
    }
    return None
  }
  if parent != base && check_reviews && !self.matches_review(dir, mr, revision) {
    return None
  }
  Some(revision)
}

///|
async fn publish_queue_batch(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  target : String,
  base : String,
  batch : Array[QueueMerge],
  comparisons~ : QueueComparisons = { revisions: Map([]), hashes: Map([]), },
) -> Unit {
  let actual = @gitops.branch_sha(dir, target)
  guard @store.queue_rule(pool, scope.id, target) is Some(rule) else { return }
  {
    let mut parent = actual
    for item in batch {
      guard comparisons.eligible_parent(
          pool,
          dir,
          scope,
          rule,
          actual,
          parent,
          item.mr,
          item.source_sha,
          item.entry,
          item.actor,
          queue_target=target,
        )
        is Some(_) else {
        return
      }
      parent = item.sha
    }
  }
  guard actual == base else { return }
  let commands = StringBuilder()
  commands.write_string("start\n")
  let tip = batch[batch.length() - 1].sha
  let sources : Set[String] = Set([])
  for item in batch {
    if !sources.contains(item.mr.source) {
      commands.write_string(
        "verify refs/heads/\{item.mr.source} \{item.source_sha}\n",
      )
      sources.insert(item.mr.source)
    }
    commands.write_string(
      "delete refs/pull/\{item.mr.number}/merge\ncreate refs/moonhub/merges/\{item.mr.id} \{item.sha}\n",
    )
  }
  commands.write_string(
    "update refs/heads/\{target} \{tip} \{base}\nprepare\ncommit\n",
  )
  let actors = batch.map(item => item.actor.0)
  actors.sort()
  let authorized = pool.with_transaction(tx => {
    let revoked : Set[Int64] = Set([])
    for i, id in actors {
      if i > 0 && actors[i - 1] == id {
        continue
      }
      if !can_publish_merge(tx, scope, @domain.UserId::new(id)) {
        revoked.insert(id)
      }
    }
    if !revoked.is_empty() {
      for item in batch {
        if revoked.contains(item.actor.0) {
          withdraw_queue_entry(
            tx,
            item.mr,
            item.entry,
            item.actor,
            "merge permission was revoked",
            dequeued=false,
          )
        }
      }
      return false
    }
    for position, item in batch {
      guard @store.start_batch(
          tx,
          base,
          item.group,
          position.to_int64(),
          position + 1 == batch.length(),
          item.entry,
        ) ==
        1 &&
        @store.save_result(
          tx,
          item.sha,
          item.mr.id,
          item.actor,
          item.job_id,
          base,
          queued=true,
        ) ==
        1 else {
        raise @domain.StaleVersion(
          message="queued merge changed before publication",
        )
      }
    }
    true
  })
  guard authorized else { return }
  ignore(
    @gitops.merge_git(
      dir,
      ["update-ref", "--no-deref", "--stdin"],
      input=commands.to_string(),
    ),
  )
  finish_queue_batch(
    pool,
    batch.map(item => (item.mr, item.actor, item.sha)),
    base,
    published_target=target,
  )
}

///|
async fn process_merge_queue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  branch : String,
  on_queue_group~ : () -> Unit = () => (),
) -> Unit {
  if recover_queue_batch(pool, scope, dir, branch) {
    return
  }
  let rule = @store.queue_rule(pool, scope.id, branch)
  let policy = rule.bind(r => r.merge_queue)
  let comparisons : QueueComparisons = { revisions: Map([]), hashes: Map([]), }
  let limit = policy
    .map(policy => policy.build_concurrency.0 + policy.maximum_batch.0)
    .unwrap_or(1L)
  let entries = @store.batch_entries(pool, scope.id, branch, limit)
  let requests = [
    for row in entries => require_merge_request(pool, scope, row.number)
  ]
  let branches = [branch]
  for mr in requests {
    if !branches.contains(mr.source) {
      branches.push(mr.source)
    }
  }
  let heads = @gitops.branch_shas(dir, branches)
  let base = heads.get(branch).unwrap_or("")
  if rule is Some(rule) &&
    policy is Some(policy) &&
    policy.effective_queue_mode() == "batched" {
    process_batched_merge_queue(
      pool,
      scope,
      dir,
      branch,
      base,
      rule,
      policy,
      entries,
      requests,
      heads,
      comparisons,
      on_queue_group~,
    )
    return
  }
  let mut parent = base
  let batch : Array[QueueMerge] = []
  let predecessors : Array[String] = []
  let mut passing = 0
  let mut batch_open = true
  let mut building = 0L
  let mut following_pending = false
  let mut leader_failure : (MergeRequest, Int64, @domain.UserId, String)? = None
  for position, entry in entries {
    let id : Int64 = entry.id
    let mr = requests[position]
    let actor_id : @domain.UserId = entry.actor_id
    try {
      guard rule is Some(rule) && policy is Some(policy) else {
        raise @domain.BadRequest(
          message="The merge queue was disabled for this branch.",
        )
      }
      if leader_failure is Some(_) &&
        position.to_int64() >= policy.maximum_batch.0 {
        break
      }
      guard !base.is_empty() else {
        raise @domain.BadRequest(message="The queue target branch is missing.")
      }
      let (actor, revision) = validate_queue_entry(
        pool,
        scope,
        mr,
        actor_id,
        entry,
        heads.get(mr.source),
      )
      // Comparison failures leave the job and approvals available for retry.
      let candidate = comparisons.eligible_parent(
        pool,
        dir,
        scope,
        rule,
        base,
        parent,
        mr,
        revision.source_sha,
        id,
        actor_id,
        queue_target=branch,
      )
      guard candidate is Some(candidate) else { break }
      let group = @store.queue_group(pool, id)
      if group is Some(group) && (group.parent_sha : String) == parent {
        let sha : String = group.head_sha
        let group_id : Int64 = group.id
        let readiness = queue_group_readiness(
          pool,
          mr,
          group,
          queue_target=branch,
        )
        if readiness is Waiting(..) {
          building += 1L
          if leader_failure is Some(_) {
            following_pending = true
          }
        }
        if readiness is Blocked(message~, ..) && position == 0 {
          if policy.only_passing {
            remove_queue_entry(pool, mr, id, actor_id, message)
            return
          }
          leader_failure = Some((mr, id, actor_id, message))
        }
        if batch_open &&
          (
            readiness is Ready ||
            (!policy.only_passing && readiness is Blocked(..))
          ) {
          batch.push({
            mr,
            actor: actor_id,
            group: group_id,
            entry: id,
            job_id: entry.job_id,
            sha,
            source_sha: revision.source_sha,
          })
          if readiness is Ready {
            passing = batch.length()
          }
          if batch.length().to_int64() == policy.maximum_batch.0 {
            break
          }
        } else {
          batch_open = false
        }
        predecessors.push(revision.source_sha)
        parent = sha
      } else {
        if building >= policy.build_concurrency.0 {
          break
        }
        if group is Some(_) {
          pool.with_transaction(tx => {
            invalidate_queue_groups(tx, scope.id, branch, from_entry=id)
          })
        }
        prepare_queue_group(
          pool,
          dir,
          mr,
          id,
          base,
          candidate,
          predecessors,
          actor,
          policy,
          queue_target=branch,
          parent_override=parent,
          on_queue_group~,
        )
        if position + 1 < entries.length() &&
          building + 1L < policy.build_concurrency.0 {
          ignore(@store.poll_queue_db(pool, scope.id, branch))
        }
        if passing == 0 {
          return
        }
        break
      }
    } catch {
      @domain.Forbidden(message~)
      | @domain.Unauthorized(message~)
      | @domain.NotFound(message~) => {
        // A revoked follower must not trigger publication of a shorter batch.
        remove_queue_entry(pool, mr, id, actor_id, message)
        return
      }
      @domain.BadRequest(message~) | @domain.StaleVersion(message~) => {
        if position == 0 {
          remove_queue_entry(pool, mr, id, actor_id, message)
          return
        }
        break
      }
      err => raise err
    }
  }
  guard policy is Some(policy) else { return }
  if passing > 0 {
    let wait_done : Bool = @store.wait_done(
      pool,
      batch[0].group,
      policy.batch_wait_minutes.0 * 60L,
    )
    if passing.to_int64() >= policy.minimum_batch.0 || wait_done {
      publish_queue_batch(
        pool,
        scope,
        dir,
        branch,
        base,
        batch[:passing].to_owned(),
        comparisons~,
      )
      if passing < entries.length() {
        ignore(@store.poll_queue_db(pool, scope.id, branch))
      }
    }
  } else if !following_pending &&
    leader_failure is Some((mr, id, actor, message)) {
    remove_queue_entry(pool, mr, id, actor, message)
  }
}

///|
pub async fn run_next_merge_queue(
  pool : @database.Database,
  root : String,
) -> Bool {
  run_next_merge_queue_step(pool, root) is Processed
}

///|
async fn run_next_merge_queue_step(
  pool : @database.Database,
  root : String,
  on_queue_group~ : () -> Unit = () => (),
) -> MergeJobStep {
  let clean_step = clean_merge_queue_ref(pool, root)
  let row = @store.next_queue(pool)
  guard row is Some(row) else { return clean_step }
  let scope : @repository.RepositoryScope = {
    id: row.repository_id,
    team_id: row.team_id,
    repo: { owner: row.owner, name: row.name, },
  }
  let branch : String = row.target_branch
  let busy_or_clean : MergeJobStep = if clean_step is Processed {
    Processed
  } else {
    Busy
  }
  let mut queued_group = false
  let step : MergeJobStep = {
    guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
      return busy_or_clean
    }
    defer work.close()
    guard @repository.try_repository_reader_lock(root, scope.id)
      is Some(lifetime) else {
      return busy_or_clean
    }
    defer lifetime.close()
    guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
      return busy_or_clean
    }
    defer lock.close()
    ignore(@store.defer_queue(pool, scope.id, branch))
    @repository.require_current_scope(pool, scope)
    let dir = @repository.resolve_repository_dir(root, scope.repo)
    @repository.recover_ref_events_locked(pool, scope, dir)
    process_merge_queue(pool, scope, dir, branch, on_queue_group=() => {
      queued_group = true
    })
    Processed
  }
  if queued_group {
    on_queue_group()
  }
  step
}

///|
async fn clean_merge_queue_ref(
  pool : @database.Database,
  root : String,
) -> MergeJobStep {
  let row = @store.cleanup_group(pool)
  guard row is Some(row) else { return Idle }
  let id : Int64 = row.id
  let repository : @domain.RepositoryId = row.repository_id
  let repo : @domain.RepoId = { owner: row.owner, name: row.name, }
  guard @repository.try_repository_reader_lock(root, repository) is Some(reader) else {
    return Busy
  }
  defer reader.close()
  guard @repository.try_repository_write_lock(root, repo) is Some(lock) else {
    return Busy
  }
  defer lock.close()
  ignore(@store.delay_cleanup(pool, id))
  @repository.require_current_scope(pool, {
    id: repository,
    team_id: row.team_id,
    repo,
  })
  let dir = @repository.resolve_repository_dir(root, repo)
  let head : String = row.head_ref
  let sha : String = row.head_sha
  let (status, value) = @gitops.merge_git_command(dir, [
    "rev-parse", "--verify", "--quiet", head,
  ])
  if status == 0 && value.trim() == sha {
    ignore(
      @gitops.merge_git(dir, ["update-ref", "--no-deref", "-d", head, sha]),
    )
  }
  // Run pins and merge receipts retain commits after the queue ref disappears.
  let pin = "refs/moonhub/merge-queue/" +
    head.strip_prefix("refs/heads/").unwrap().to_owned()
  ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", "-d", pin, sha]))
  ignore(@store.complete_cleanup(pool, id))
  Processed
}
