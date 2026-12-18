///|
async fn queue_candidate_commit(
  dir : String,
  mr : MergeRequest,
  source : String,
  parent : String,
  actor : @domain.CurrentUser,
  merge_method : String,
) -> String {
  let revision = @gitops.compare_commits(dir, source, parent, mr.target)
  let tree = @gitops.merged_tree(dir, revision)
  let revision = { ..revision, merge_tree: tree, }
  if merge_method == "merge" {
    return prepare_merge_commit(dir, mr, revision, actor)
  }
  if merge_method == "rebase" {
    return rebase_queue_commits(dir, revision, tree)
  }
  let sha = @gitops.merge_git(
      dir,
      ["commit-tree", tree, "-p", parent],
      input="\{mr.title} (!\{mr.number})\n\n\{mr.description}\n",
    )
    .trim()
    .to_owned()
  guard @gitops.valid_commit_sha(sha) else {
    raise @domain.BadRequest(message="Could not create a squash candidate.")
  }
  sha
}

///|
async fn rebase_queue_commits(
  dir : String,
  revision : MergeRevision,
  tree : String,
) -> String {
  let commits = @domain.split_lines(
    @gitops.merge_git(dir, [
      "rev-list",
      "--reverse",
      "--topo-order",
      "--no-merges",
      "--max-count=101",
      revision.base_sha + ".." + revision.source_sha,
    ]),
  )
  guard !commits.is_empty() && commits.length() <= 100 else {
    raise @domain.BadRequest(
      message="Merge queue rebase requires 1 to 100 commits.",
    )
  }
  let mut parent = revision.target_sha
  for commit in commits {
    let raw = @gitops.merge_git(dir, [
      "show", "--no-patch", "--format=%P%x00%an%x00%ae%x00%aI%x00%B", commit,
    ])
    let fields = raw.split("\u0000").map(part => part.to_owned()).collect()
    guard fields.length() == 5 && @gitops.valid_commit_sha(fields[0]) else {
      raise @domain.BadRequest(
        message="Could not read the original rebase commit.",
      )
    }
    let (status, output) = @gitops.merge_git_command(dir, [
      "merge-tree",
      "--write-tree",
      "--merge-base=" + fields[0],
      parent,
      commit,
    ])
    let next_tree = output.trim().to_owned()
    guard status == 0 && @gitops.valid_commit_sha(next_tree) else {
      raise @domain.BadRequest(
        message="Could not replay a commit without conflicts.",
      )
    }
    let sha = @gitops.merge_git_command(
      dir,
      ["commit-tree", next_tree, "-p", parent],
      input=fields[4],
      author=(fields[1], fields[2], fields[3]),
    )
    parent = sha.1.trim().to_owned()
    guard sha.0 == 0 && @gitops.valid_commit_sha(parent) else {
      raise @domain.BadRequest(message="Could not write the rebased commit.")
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
  parent : String,
  source : String,
  actor : @domain.CurrentUser,
  policy : MergeQueuePolicy,
) -> Unit {
  let sha = queue_candidate_commit(
    dir,
    mr,
    source,
    parent,
    actor,
    policy.merge_method,
  )
  let name = "refs/heads/gh-readonly-queue/\{mr.target}/pr-\{mr.number}-\{sha}-" +
    @identity.random_hex(8)
  let pin = "refs/moonhub/merge-queue/" +
    name.strip_prefix("refs/heads/").unwrap().to_owned()
  ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", pin, sha]))
  errdefer (@async.protect_from_cancel(() => {
    ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", "-d", pin, sha]))
  }) catch {
    _ => println("merge queue pin cleanup failed for \{pin}")
  })
  pool.with_client(client => {
    ignore(
      client.execute(
        "INSERT INTO merge_queue_group (entry_id, base_sha, parent_sha, head_sha, head_ref, deadline) VALUES (?, ?, ?, ?, ?, CAST(strftime('%s', 'now') AS BIGINT) + ?)",
        params=[entry, base, parent, sha, name, policy.timeout_minutes * 60L],
      ),
    )
  })
}

///|
async fn queue_group_readiness(
  pool : @database.Database,
  mr : MergeRequest,
  group : @database.DbRow,
) -> MergeReadiness {
  let state : String = group.get_name("state")
  let group_id : Int64 = group.get_name("id")
  let sha : String = group.get_name("head_sha")
  let expired : Bool = group.get_name("expired")
  let deadline_ms = (group.get_name("deadline") : Int64) * 1000L
  pool.with_client(client => {
    let mut waiting = if state == "pending" {
      Waiting("checks_pending", "Discovering merge group workflows.")
    } else {
      Ready
    }
    for
      rule in client.query_all(
        "SELECT workflow_path, '' AS kind, '' AS name FROM branch_required_check WHERE repository_id = ? AND branch = ? AND whole_workflow = 1 UNION ALL SELECT workflow_path, kind, name FROM branch_required_result WHERE repository_id = ? AND branch = ? ORDER BY workflow_path, kind, name",
        params=[mr.repository_id, mr.target, mr.repository_id, mr.target],
      ) {
      let path : String = rule.get_name("workflow_path")
      let kind : String = rule.get_name("kind")
      let run = client.query_opt(
        "SELECT id, commit_sha, status AS state, conclusion, finished_at_ms FROM pipeline_current_run WHERE merge_group_id = ? AND workflow_path = ? AND commit_sha = ? AND repository_id = ?",
        params=[group_id, path, sha, mr.repository_id],
      )
      let result = match run {
        None if state == "pending" =>
          Waiting("checks_pending", "Discovering " + path)
        None => {
          let diagnostic : String = group.get_name("last_error")
          let detail = if diagnostic.is_empty() { "" } else { " " + diagnostic }
          Blocked(
            "checks_failed",
            "Required merge_group workflow did not run: " + path + "." + detail,
          )
        }
        Some(run) if kind.is_empty() =>
          if (run.get_name("conclusion") : String?) == Some("success") &&
            (run.get_name("state") : String) == "completed" {
            let finished : Int64? = run.get_name("finished_at_ms")
            if finished is Some(time) && time >= deadline_ms {
              Blocked("checks_failed", "Merge group required checks timed out.")
            } else {
              Ready
            }
          } else {
            incomplete_required_check(
              run.get_name("state"),
              "Required merge group check did not pass: " + path,
            )
          }
        Some(_) => {
          let name : String = rule.get_name("name")
          named_result_readiness(
            client,
            mr.repository_id,
            run,
            kind,
            name,
            path + " :: " + kind + " :: " + name,
            deadline_ms~,
          )
        }
      }
      match result {
        Blocked(_, _) => return result
        Waiting(_, _) if waiting is Ready => waiting = result
        _ => ()
      }
    }
    if expired && waiting is Waiting(_, _) {
      Blocked("checks_failed", "Merge group required checks timed out.")
    } else {
      waiting
    }
  })
}

///|
async fn validate_queue_entry(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  actor_id : @domain.UserId,
  version : Int64,
  source : String?,
) -> (@domain.CurrentUser, MergeRevision) {
  let actor = validate_merging_actor(pool, scope, actor_id)
  guard mr.status == "open" && !mr.draft && mr.version == version else {
    raise @domain.StaleVersion(
      message="The queued pull request changed. Review it and enqueue it again.",
    )
  }
  let revision = merge_revision(pool, mr)
  guard source == Some(revision.source_sha) &&
    revision.target_branch == mr.target else {
    raise @domain.StaleVersion(
      message="The queued source branch changed. Review it and enqueue it again.",
    )
  }
  let execution_approved = pool.with_client(client => {
    client.with_read_snapshot(reader => {
      queue_execution_approved(reader, scope.team_id, mr, revision.source_sha)
    })
  })
  guard execution_approved else {
    raise @domain.Forbidden(
      message="Approval to run workflows for the queued source is no longer valid.",
    )
  }
  let (approved, blocked) = merge_review_counts(pool, scope, mr)
  let required = required_merge_approvals(pool, scope, mr.target)
  guard approved >= required && blocked == 0L else {
    raise @domain.BadRequest(
      message="The queued pull request no longer meets the review requirements.",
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
  sha : String
  source_sha : String
}

///|
async fn finish_queue_batch(
  pool : @database.Database,
  completed : Array[(MergeRequest, @domain.UserId, String)],
  base : String,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(tx => {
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
        )
      }
    })
  })
}

///|
async fn recover_queue_batch(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  branch : String,
) -> Bool {
  let recovery = pool.with_client(client => {
    client.query_all(
      "SELECT q.id, m.number, j.actor_id, j.result_sha, q.batch_base_sha, q.batch_position FROM merge_queue_entry q JOIN merge_request m ON m.id = q.merge_request_id JOIN merge_job j ON j.merge_request_id = m.id WHERE m.repository_id = ? AND m.target_branch = ? AND q.active = 1 AND j.result_sha IS NOT NULL ORDER BY q.batch_position, q.id",
      params=[scope.id, branch],
    )
  })
  guard !recovery.is_empty() else { return false }
  let completed : Array[(MergeRequest, @domain.UserId, String)] = []
  let base : String = recovery[0].get_name("batch_base_sha")
  for row in recovery {
    let mr = require_merge_request(pool, scope, row.get_name("number"))
    let result : String = row.get_name("result_sha")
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
      (row.get_name("batch_base_sha") : String) == base else {
      raise @domain.BadRequest(
        message="Merge queue recovery receipt does not match its saved batch.",
      )
    }
    completed.push((mr, row.get_name("actor_id"), result))
  }
  if completed.is_empty() {
    // Git did not commit the ref transaction. Clear the intent before a new
    // batch is selected so an interrupted attempt cannot affect its ordering.
    pool.with_client(client => {
      client.with_transaction(tx => {
        for row in recovery {
          let id : Int64 = row.get_name("id")
          ignore(
            tx.execute(
              "UPDATE merge_queue_entry SET batch_base_sha = NULL, batch_group_id = NULL, batch_position = NULL, batch_last = 0 WHERE id = ?",
              params=[id],
            ),
          )
          ignore(
            tx.execute(
              "UPDATE merge_job SET status = 'pending', result_sha = NULL WHERE merge_request_id = (SELECT merge_request_id FROM merge_queue_entry WHERE id = ?)",
              params=[id],
            ),
          )
        }
      })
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
async fn publish_queue_batch(
  pool : @database.Database,
  dir : String,
  target : String,
  base : String,
  batch : Array[QueueMerge],
) -> Unit {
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
      "create refs/moonhub/merges/\{item.mr.id} \{item.sha}\n",
    )
  }
  commands.write_string(
    "update refs/heads/\{target} \{tip} \{base}\nprepare\ncommit\n",
  )
  pool.with_client(client => {
    client.with_transaction(tx => {
      for position, item in batch {
        ignore(
          tx.execute(
            "UPDATE merge_queue_entry SET batch_base_sha = ?, batch_group_id = ?, batch_position = ?, batch_last = ? WHERE id = ?",
            params=[
              base,
              item.group,
              position.to_int64(),
              position + 1 == batch.length(),
              item.entry,
            ],
          ),
        )
        ignore(
          tx.execute(
            "UPDATE merge_job SET status = 'running', result_sha = ?, updated_at = datetime('now') WHERE merge_request_id = ?",
            params=[item.sha, item.mr.id],
          ),
        )
      }
    })
  })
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
  )
}

///|
async fn process_merge_queue(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  dir : String,
  branch : String,
) -> Unit {
  if recover_queue_batch(pool, scope, dir, branch) {
    return
  }
  let policy = merge_queue_policy(pool, scope.id, branch)
  let limit = policy
    .map(policy => policy.build_concurrency + policy.maximum_batch)
    .unwrap_or(1L)
  let entries = pool.with_client(client => {
    client.query_all(
      "SELECT q.id, m.number, j.actor_id, j.version FROM merge_queue_entry q JOIN merge_request m ON m.id = q.merge_request_id JOIN merge_job j ON j.merge_request_id = m.id WHERE m.repository_id = ? AND m.target_branch = ? AND q.active = 1 ORDER BY q.priority, q.id LIMIT ?",
      params=[scope.id, branch, limit],
    )
  })
  let requests = [
    for row in entries => {
      require_merge_request(pool, scope, row.get_name("number"))
    }
  ]
  let branches = [branch]
  for mr in requests {
    if !branches.contains(mr.source) {
      branches.push(mr.source)
    }
  }
  let heads = @gitops.branch_shas(dir, branches)
  let base = heads.get(branch).unwrap_or("")
  let mut parent = base
  let batch : Array[QueueMerge] = []
  let mut passing = 0
  let mut batch_open = true
  let mut building = 0L
  let mut following_pending = false
  let mut leader_failure : (MergeRequest, Int64, @domain.UserId, String)? = None
  for position, entry in entries {
    let id : Int64 = entry.get_name("id")
    let mr = requests[position]
    let actor_id : @domain.UserId = entry.get_name("actor_id")
    try {
      guard policy is Some(policy) else {
        raise @domain.BadRequest(
          message="The merge queue was disabled for this branch.",
        )
      }
      if leader_failure is Some(_) &&
        position.to_int64() >= policy.maximum_batch {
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
        entry.get_name("version"),
        heads.get(mr.source),
      )
      let group = pool.with_client(client => {
        client.query_opt(
          "SELECT *, deadline <= CAST(strftime('%s', 'now') AS BIGINT) AS expired FROM merge_queue_group WHERE entry_id = ? AND state IN ('pending', 'checking')",
          params=[id],
        )
      })
      if group is Some(group) &&
        (group.get_name("parent_sha") : String) == parent {
        let sha : String = group.get_name("head_sha")
        let group_id : Int64 = group.get_name("id")
        let readiness = queue_group_readiness(pool, mr, group)
        if readiness is Waiting(_, _) {
          building += 1L
          if leader_failure is Some(_) {
            following_pending = true
          }
        }
        if readiness is Blocked(_, message) && position == 0 {
          if policy.only_passing {
            remove_queue_entry(pool, mr, id, actor_id, message)
            return
          }
          leader_failure = Some((mr, id, actor_id, message))
        }
        if batch_open &&
          (
            readiness is Ready ||
            (!policy.only_passing && readiness is Blocked(_, _))
          ) {
          batch.push({
            mr,
            actor: actor_id,
            group: group_id,
            entry: id,
            sha,
            source_sha: revision.source_sha,
          })
          if readiness is Ready {
            passing = batch.length()
          }
          if batch.length().to_int64() == policy.maximum_batch {
            break
          }
        } else {
          batch_open = false
        }
        parent = sha
      } else {
        if building >= policy.build_concurrency {
          break
        }
        if group is Some(_) {
          pool.with_client(client => {
            client.with_transaction(tx => {
              invalidate_queue_groups(tx, scope.id, branch, from_entry=id)
            })
          })
        }
        prepare_queue_group(
          pool,
          dir,
          mr,
          id,
          base,
          parent,
          revision.source_sha,
          actor,
          policy,
        )
        if passing == 0 {
          return
        }
        break
      }
    } catch {
      @domain.BadRequest(message~)
      | @domain.StaleVersion(message~)
      | @domain.Forbidden(message~)
      | @domain.Unauthorized(message~)
      | @domain.NotFound(message~)
      | @gitops.Failure(message~) => {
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
    let wait_done : Bool = pool.with_client(client => {
      client
      .query_one(
        "UPDATE merge_queue_group SET ready_since = COALESCE(ready_since, CAST(strftime('%s', 'now') AS BIGINT)) WHERE id = ? RETURNING ready_since + ? <= CAST(strftime('%s', 'now') AS BIGINT) AS wait_done",
        params=[batch[0].group, policy.batch_wait_minutes * 60L],
      )
      .get_name("wait_done")
    })
    if passing.to_int64() >= policy.minimum_batch || wait_done {
      publish_queue_batch(pool, dir, branch, base, batch[:passing].to_owned())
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
  let cleaned = clean_merge_queue_ref(pool, root)
  let row = pool.with_client(client => {
    client.query_opt(
      "SELECT r.id AS repository_id, r.team_id, r.name, t.name_key AS owner, m.target_branch FROM merge_queue_entry q JOIN merge_request m ON m.id = q.merge_request_id JOIN repository r ON r.id = m.repository_id JOIN team t ON t.id = r.team_id WHERE r.ready = 1 AND q.active = 1 AND q.poll_after <= CAST(strftime('%s', 'now') AS BIGINT) ORDER BY q.poll_after, q.id LIMIT 1",
    )
  })
  guard row is Some(row) else { return cleaned }
  let scope : @repository.RepositoryScope = {
    id: row.get_name("repository_id"),
    team_id: row.get_name("team_id"),
    repo: { owner: row.get_name("owner"), name: row.get_name("name"), },
  }
  let branch : String = row.get_name("target_branch")
  // Advance the cursor before touching Git so a busy or broken repository
  // leaves room for the other branches on this worker.
  pool.with_client(client => {
    ignore(
      client.execute(
        "UPDATE merge_queue_entry SET poll_after = CAST(strftime('%s', 'now') AS BIGINT) + 2 WHERE id IN (SELECT q.id \{active_queue_entries})",
        params=[scope.id, branch],
      ),
    )
  })
  guard @repository.try_repository_work_lock(root, scope.id) is Some(work) else {
    return true
  }
  defer work.close()
  guard @repository.try_repository_reader_lock(root, scope.id) is Some(lifetime) else {
    return true
  }
  defer lifetime.close()
  guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
    return true
  }
  defer lock.close()
  @repository.require_current_scope(pool, scope)
  let dir = @repository.resolve_repository_dir(root, scope.repo)
  @repository.recover_ref_events_locked(pool, scope, dir)
  process_merge_queue(pool, scope, dir, branch)
  true
}

///|
async fn clean_merge_queue_ref(
  pool : @database.Database,
  root : String,
) -> Bool {
  let row = pool.with_client(client => {
    client.query_opt(
      "SELECT g.id, g.head_ref, g.head_sha, r.id AS repository_id, r.team_id, r.name, t.name_key AS owner FROM merge_queue_group g JOIN merge_queue_entry q ON q.id = g.entry_id JOIN merge_request m ON m.id = q.merge_request_id JOIN repository r ON r.id = m.repository_id JOIN team t ON t.id = r.team_id WHERE g.ref_cleaned = 0 AND g.state IN ('merged', 'failed', 'obsolete') AND g.retry_after <= CAST(strftime('%s', 'now') AS BIGINT) AND r.ready = 1 ORDER BY g.retry_after, g.id LIMIT 1",
    )
  })
  guard row is Some(row) else { return false }
  let id : Int64 = row.get_name("id")
  let repository : @domain.RepositoryId = row.get_name("repository_id")
  let repo : @domain.RepoId = {
    owner: row.get_name("owner"),
    name: row.get_name("name"),
  }
  pool.with_client(client => {
    ignore(
      client.execute(
        "UPDATE merge_queue_group SET retry_after = CAST(strftime('%s', 'now') AS BIGINT) + 5 WHERE id = ?",
        params=[id],
      ),
    )
  })
  guard @repository.try_repository_reader_lock(root, repository) is Some(reader) else {
    return true
  }
  defer reader.close()
  guard @repository.try_repository_write_lock(root, repo) is Some(lock) else {
    return true
  }
  defer lock.close()
  @repository.require_current_scope(pool, {
    id: repository,
    team_id: row.get_name("team_id"),
    repo,
  })
  let dir = @repository.resolve_repository_dir(root, repo)
  let head : String = row.get_name("head_ref")
  let sha : String = row.get_name("head_sha")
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
  pool.with_client(client => {
    ignore(
      client.execute(
        "UPDATE merge_queue_group SET ref_cleaned = 1 WHERE id = ?",
        params=[id],
      ),
    )
  })
  true
}
