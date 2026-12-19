///|
pub const MaxRequiredChecks = 16

///|
pub(all) struct BranchProtection {
  approvals : Int64
  checks : Array[@v1.RequiredCheck]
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
  let checks = if mutation is Protect(rule) { rule.checks } else { [] }
  guard !@gitops.is_merge_queue_branch(branch) &&
    !branch.is_empty() &&
    branch.length() <= 200 &&
    !branch.contains_char('\u{0}') else {
    raise @domain.BadRequest(message="invalid branch protection rule")
  }
  if mutation is Protect(rule) {
    guard rule.approvals == 0L || rule.approvals == 1L else {
      raise @domain.BadRequest(message="invalid branch protection rule")
    }
  }
  if mutation is Protect({ merge_queue: Set(queue), .. }) {
    guard queue.valid() else {
      raise @domain.BadRequest(message="invalid merge queue settings")
    }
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
  let unique : Array[@v1.RequiredCheck] = []
  for selector in checks {
    let (path, kind, name) = selector.parts()
    if !kind.is_empty() &&
      (
        name.trim().is_empty() ||
        name.length() > 200 ||
        name.contains("::") ||
        name.iter().any(c => c.to_int() < 32)
      ) {
      raise @domain.BadRequest(
        message="named results use workflow.yml::job::name or workflow.yml::check::name",
      )
    }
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
    unique.push(selector)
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
      let previous_queue = @store.lock_rule(tx, scope.id, branch).bind(row => {
        row.merge_queue
      })
      let merge_queue = if mutation is Protect(rule) {
        rule.merge_queue.apply(previous_queue)
      } else {
        None
      }
      let previous = @store.required_results(tx.reader(), scope.id, branch)
      let changed = previous.length() != checks.length() ||
        previous.iter().any(path => !checks.contains(path))
      if mutation is Protect(rule) {
        let _ = @store.put_rule(
          tx,
          scope.id,
          branch,
          rule.approvals,
          rule.allow_self_approval,
          merge_queue,
        )
      } else {
        let _ = @store.delete_rule(tx, scope.id, branch)
      }
      ignore(@store.clear_checks(tx, scope.id, branch))
      for check in checks {
        @store.put_check(tx, scope.id, branch, check)
      }
      ignore(
        @store.refresh_checks(
          tx,
          if changed || (previous_queue is Some(_)) != (merge_queue is Some(_)) {
            1L
          } else {
            0L
          },
          scope.id,
          branch,
        ),
      )
      if previous_queue != merge_queue || (previous_queue is Some(_) && changed) {
        invalidate_queue_groups(tx, scope.id, branch)
      }
      let (kind, detail) = match mutation {
        Protect(rule) =>
          (
            "branch_protected",
            "\{branch}; required approvals: \{rule.approvals}; allow self approval: \{rule.allow_self_approval}; merge queue: \{merge_queue is Some(_)}; checks: " +
            checks.map(check => check.selector()).join(", "),
          )
        Remove => ("branch_unprotected", branch)
      }
      let _ = @repo_db.record_audit(tx, scope.id, actor.id, kind, detail)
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
        @store.protected_branch(client, scope.id, branch.to_owned()) is Some(_)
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
  checks : Array[@v1.RequiredCheck]
  merge_queue : MergeQueuePolicy?
}

///|
pub async fn branch_rules(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> Array[BranchRule] {
  pool.with_client(client => {
    client.with_read_snapshot(tx => {
      let rows = @store.list_rules(tx, scope.id)
      [
        for row in rows => {
          let branch : String = row.branch
          {
            branch,
            required_approvals: row.required_approvals,
            allow_self_approval: row.allow_self_approval,
            checks: @store.required_results(tx, scope.id, branch),
            merge_queue: row.merge_queue,
          }
        }
      ]
    })
  })
}
