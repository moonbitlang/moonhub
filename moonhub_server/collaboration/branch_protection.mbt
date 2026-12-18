///|
pub const MaxRequiredChecks = 16

///|
pub(all) struct BranchProtection {
  approvals : Int64
  checks : Array[String]
  allow_self_approval : Bool
  merge_queue : @core.Patch[MergeQueuePolicy]
}

///|
pub(all) enum BranchRuleMutation {
  Remove
  Protect(BranchProtection)
}

///|
pub async fn save_branch_rule(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  branch : String,
  mutation : BranchRuleMutation,
  write_token? : String,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  require_branch_rule_manager(pool, actor, scope)
  let protect = mutation is Protect(_)
  let { approvals, checks, allow_self_approval, merge_queue, } = match
    mutation {
    Protect(rule) => rule
    Remove =>
      {
        approvals: 0L,
        checks: [],
        allow_self_approval: false,
        merge_queue: Clear,
      }
  }
  guard !@gitops.is_merge_queue_branch(branch) &&
    !branch.is_empty() &&
    branch.length() <= 200 &&
    !branch.contains_char('\u{0}') &&
    (approvals == 0L || approvals == 1L) else {
    raise @domain.BadRequest(message="invalid branch protection rule")
  }
  let queue = merge_queue.apply(None).unwrap_or(default_merge_queue_policy())
  guard queue.build_concurrency >= 1L &&
    queue.build_concurrency <= 100L &&
    queue.timeout_minutes >= 1L &&
    queue.timeout_minutes <= 1440L &&
    queue.minimum_batch >= 1L &&
    queue.minimum_batch <= queue.maximum_batch &&
    queue.maximum_batch <= 100L &&
    queue.batch_wait_minutes >= 1L &&
    queue.batch_wait_minutes <= 1440L &&
    ["merge", "squash", "rebase"].contains(queue.merge_method) else {
    raise @domain.BadRequest(message="invalid merge queue settings")
  }
  let (code, _) = @gitops.merge_git_command(git_dir, [
    "check-ref-format",
    "refs/heads/\{branch}",
  ])
  guard code == 0 else {
    raise @domain.BadRequest(message="invalid branch protection rule")
  }
  guard checks.length() <= MaxRequiredChecks else {
    raise @domain.BadRequest(
      message="at most \{MaxRequiredChecks} required results are supported",
    )
  }
  let unique : Map[String, Bool] = Map([])
  let selected : Array[(String, String, String)] = []
  for selector in checks {
    let (path, kind, name) = required_result_selector(selector)
    selected.push((path, kind, name))
    let parts = path.split("/").collect()
    guard parts.length() == 3 &&
      parts[0] == ".github" &&
      parts[1] == "workflows" &&
      path.length() <= 240 &&
      parts[2].length() > 4 &&
      (path.has_suffix(".yml") || path.has_suffix(".yaml")) &&
      parts[2].get_char(0) is Some(first) &&
      (first.is_ascii_alphabetic() || first.is_ascii_digit() || first == '_') &&
      parts[2]
      .iter()
      .all(ch => {
        ch.is_ascii_alphabetic() ||
        ch.is_ascii_digit() ||
        ['_', '-', '.'].contains(ch)
      }) &&
      !unique.contains(selector) else {
      raise @domain.BadRequest(
        message="required checks must be unique YAML paths directly under .github/workflows",
      )
    }
    unique[selector] = true
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      // A token can be revoked while the request waits for the body or lock.
      if write_token is Some(token) {
        let current = @identity.authenticate_access_token_tx(tx, token, "write")
        guard current.id == actor.id &&
          @identity.can_manage_team_tx(tx, current, scope.team_id) else {
          raise @domain.Forbidden(message="team owner or admin required")
        }
      }
      let previous_queue = tx
        .query_opt(
          "SELECT * FROM branch_rule WHERE repository_id = ? AND branch = ?",
          params=[scope.id, branch],
        )
        .bind(row => {
          if (row.get_name("merge_queue") : Bool) {
            Some(MergeQueuePolicy::from_row(row))
          } else {
            None
          }
        })
      let merge_queue = if protect {
        merge_queue.apply(previous_queue)
      } else {
        None
      }
      let queue = merge_queue.unwrap_or(default_merge_queue_policy())
      let previous = required_result_strings(tx.reader(), scope.id, branch)
      let required = if protect { checks } else { [] }
      let changed = previous.length() != required.length() ||
        previous.iter().any(path => !required.contains(path))
      if protect {
        let _ = tx.execute(
          "INSERT INTO branch_rule (repository_id, branch, required_approvals, allow_self_approval, merge_queue, queue_build_concurrency, queue_timeout_minutes, queue_merge_method, queue_minimum_batch, queue_maximum_batch, queue_batch_wait_minutes, queue_only_passing) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (repository_id, branch) DO UPDATE SET required_approvals = excluded.required_approvals, allow_self_approval = excluded.allow_self_approval, merge_queue = excluded.merge_queue, queue_build_concurrency = excluded.queue_build_concurrency, queue_timeout_minutes = excluded.queue_timeout_minutes, queue_merge_method = excluded.queue_merge_method, queue_minimum_batch = excluded.queue_minimum_batch, queue_maximum_batch = excluded.queue_maximum_batch, queue_batch_wait_minutes = excluded.queue_batch_wait_minutes, queue_only_passing = excluded.queue_only_passing",
          params=[
            scope.id,
            branch,
            approvals,
            allow_self_approval,
            merge_queue is Some(_),
            queue.build_concurrency,
            queue.timeout_minutes,
            queue.merge_method,
            queue.minimum_batch,
            queue.maximum_batch,
            queue.batch_wait_minutes,
            queue.only_passing,
          ],
        )
      } else {
        let _ = tx.execute(
          "DELETE FROM branch_rule WHERE repository_id = ? AND branch = ?",
          params=[scope.id, branch],
        )
      }
      ignore(
        tx.execute(
          "DELETE FROM branch_required_check WHERE repository_id = ? AND branch = ?",
          params=[scope.id, branch],
        ),
      )
      if protect {
        for (path, kind, name) in selected {
          ignore(
            tx.execute(
              "INSERT INTO branch_required_check(repository_id,branch,workflow_path,whole_workflow) VALUES(?,?,?,?) ON CONFLICT(repository_id,branch,workflow_path) DO UPDATE SET whole_workflow=MAX(branch_required_check.whole_workflow,excluded.whole_workflow)",
              params=[scope.id, branch, path, kind.is_empty()],
            ),
          )
          if !kind.is_empty() {
            ignore(
              tx.execute(
                "INSERT INTO branch_required_result(repository_id,branch,workflow_path,kind,name) VALUES(?,?,?,?,?)",
                params=[scope.id, branch, path, kind, name],
              ),
            )
          }
        }
      }
      ignore(
        tx.execute(
          "UPDATE merge_request SET checks_poll_after = 0, check_generation = check_generation + ? WHERE repository_id = ? AND target_branch = ? AND status = 'open'",
          params=[
            if changed ||
              (previous_queue is Some(_)) != (merge_queue is Some(_)) {
              1L
            } else {
              0L
            },
            scope.id,
            branch,
          ],
        ),
      )
      if previous_queue != merge_queue || (previous_queue is Some(_) && changed) {
        invalidate_queue_groups(tx, scope.id, branch)
      }
      let _ = tx.execute(
        "INSERT INTO repository_audit (repository_id, actor_id, kind, detail) VALUES (?, ?, ?, ?)",
        params=[
          scope.id,
          actor.id,
          if protect {
            "branch_protected"
          } else {
            "branch_unprotected"
          },
          "\{branch}; required approvals: \{approvals}; allow self approval: \{allow_self_approval}; merge queue: \{merge_queue is Some(_)}; checks: " +
          checks.join(", "),
        ],
      )
    })
  })
}

///|
async fn require_branch_rule_manager(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
) -> Unit {
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="team owner or admin required")
  }
}

///|
pub async fn managed_branch_rules(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
) -> Array[BranchRule] {
  require_branch_rule_manager(pool, actor, scope)
  let rules = branch_rules(pool, scope)
  @repository.require_repository_read(pool, Some(actor), scope)
  require_branch_rule_manager(pool, actor, scope)
  rules
}

///|
pub async fn change_branch_rule(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  branch : String,
  mutation : BranchRuleMutation,
  write_token? : String,
) -> Unit {
  require_branch_rule_manager(pool, actor, scope)
  @repository.with_repository_write(pool, root, actor, scope, (scope, git_dir) => {
    save_branch_rule(
      pool,
      scope,
      git_dir,
      actor,
      branch,
      mutation,
      write_token?,
    )
  })
}

///|
// Authentication is transport-specific; all writers share these ref restrictions.
pub async fn check_received_ref_rules(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  updates : String,
  ref_transaction~ : Bool = false,
) -> Unit {
  let lines = @domain.split_lines(updates)
  for line in lines {
    let fields = line.split(" ").map(value => value.to_owned()).collect()
    guard fields.length() == 3 &&
      @gitops.valid_commit_sha(fields[0]) &&
      @gitops.valid_commit_sha(fields[1]) else {
      raise @domain.BadRequest(message="invalid ref update")
    }
    let reference = fields[2]
    // Git can report an implicit HEAD update alongside the matching branch
    // update in its reference-transaction hook. Clients still cannot push HEAD.
    if ref_transaction && reference == "HEAD" {
      let matching_branch_prefix = "\{fields[0]} \{fields[1]} refs/heads/"
      guard lines
        .iter()
        .any(update => update.has_prefix(matching_branch_prefix)) else {
        raise @domain.Forbidden(message="unmatched implicit HEAD update")
      }
      continue
    }
    guard reference.has_prefix("refs/heads/") ||
      reference.has_prefix("refs/tags/") else {
      raise @domain.Forbidden(message="only branch and tag updates are allowed")
    }
    if reference.strip_prefix("refs/heads/") is Some(branch) {
      guard !@gitops.is_merge_queue_branch(branch.to_owned()) else {
        raise @domain.Forbidden(message="merge queue branches are read-only")
      }
      let is_protected = pool.with_client(client => {
        client.query_opt(
          "SELECT branch FROM branch_rule WHERE repository_id = ? AND branch = ?",
          params=[scope.id, branch.to_owned()],
        )
        is Some(_)
      })
      guard !is_protected else {
        raise @domain.Forbidden(
          message="branch '\{branch}' is protected; use a merge request",
        )
      }
    }
  }
}

///|
pub struct BranchRule {
  branch : String
  required_approvals : Int64
  allow_self_approval : Bool
  checks : Array[String]
  merge_queue : MergeQueuePolicy?
}

///|
pub async fn branch_rules(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> Array[BranchRule] {
  pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let rows = tx.query_all(
        "SELECT * FROM branch_rule WHERE repository_id = ? ORDER BY branch",
        params=[scope.id],
      )
      [
        for row in rows => {
          let branch : String = row.get_name("branch")
          {
            branch,
            required_approvals: row.get_name("required_approvals"),
            allow_self_approval: row.get_name("allow_self_approval"),
            checks: required_result_strings(tx, scope.id, branch),
            merge_queue: if (row.get_name("merge_queue") : Bool) {
              Some(MergeQueuePolicy::from_row(row))
            } else {
              None
            },
          }
        }
      ]
    })
  })
}
