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
  dismiss_stale_approvals? : Bool,
  require_last_push_approval? : Bool,
  preserve_approvals_on_equivalent_rebase? : Bool,
  check_policy? : String,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  require_branch_rule_manager(pool, actor, scope)
  if check_policy is Some(policy) &&
    !["candidate", "strict", "loose"].contains(policy) {
    raise @domain.BadRequest(message="invalid branch check policy")
  }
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
    match selector {
      Status(app_slug, context) => {
        guard valid_status_app_slug(app_slug) && valid_status_context(context) else {
          raise @domain.BadRequest(
            message="external status selectors use app::slug::context with a valid App slug and status name",
          )
        }
        guard !unique.contains(selector) else {
          raise @domain.BadRequest(message="required checks must be unique")
        }
        unique.push(selector)
      }
      _ => {
        let (path, kind, name) = selector.parts()
        if !kind.is_empty() &&
          (
            name.trim().is_empty() ||
            name.length() > 200 ||
            name.contains("::") ||
            name.iter().any(c => c.to_int() < 32)
          ) {
          raise @domain.BadRequest(
            message="named results use workflow.yml::job::name, workflow.yml::check::name, or app::slug::status",
          )
        }
        guard @domain.valid_workflow_path(path) && !unique.contains(selector) else {
          raise @domain.BadRequest(
            message="required checks must be unique YAML paths directly under .github/workflows or app::slug::status selectors",
          )
        }
        unique.push(selector)
      }
    }
  }
  pool.with_transaction(tx => {
    // A token can be revoked while the request waits for the body or lock.
    if write_token is Some(token) {
      let current = @identity.authenticate_access_token_tx(tx, token, "write")
      guard current.id == actor.id &&
        @identity.can_manage_team_tx(tx, current, scope.team_id) else {
        raise @domain.Forbidden(message="team owner or admin required")
      }
    }
    let existing = @store.lock_rule(tx, scope.id, branch)
    let previous_policy = existing
      .map(row => row.check_policy)
      .unwrap_or("candidate")
    let policy = check_policy.unwrap_or(previous_policy)
    let dismiss_stale = dismiss_stale_approvals.unwrap_or(
      existing.map(r => r.dismiss_stale_approvals).unwrap_or(true),
    )
    let last_push = require_last_push_approval.unwrap_or(
      existing.map(r => r.require_last_push_approval).unwrap_or(false),
    )
    let preserve_rebase = preserve_approvals_on_equivalent_rebase.unwrap_or(
      existing
      .map(r => r.preserve_approvals_on_equivalent_rebase)
      .unwrap_or(false),
    )
    let previous_queue = existing.bind(row => row.merge_queue)
    let merge_queue = if mutation is Protect(rule) {
      rule.merge_queue.apply(previous_queue)
    } else {
      None
    }
    let previous = @store.required_results(tx.reader(), scope.id, branch)
    let changed = policy != previous_policy ||
      previous.length() != checks.length() ||
      previous.iter().any(path => !checks.contains(path))
    if mutation is Protect(rule) {
      let _ = @store.put_rule(
        tx,
        scope.id,
        branch,
        rule.approvals,
        rule.allow_self_approval,
        merge_queue,
        dismiss_stale,
        last_push,
        preserve_rebase,
        policy,
      )
    } else {
      let _ = @store.delete_rule(tx, scope.id, branch)
    }
    ignore(@store.clear_checks(tx, scope.id, branch))
    ignore(@store.clear_required_statuses(tx, scope.id, branch))
    for check in checks {
      match check {
        Status(app_slug, context) => {
          let app = @store.find_active_status_app_by_slug(
            tx,
            scope.id,
            app_slug,
          )
          guard app is Some(app) else {
            raise @domain.BadRequest(
              message="unknown or revoked external status App: " + app_slug,
            )
          }
          ignore(
            @store.put_required_status(tx, scope.id, branch, app.id, context),
          )
        }
        _ => @store.put_check(tx, scope.id, branch, check)
      }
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
          checks.map(check => check.selector()).join(", ") +
          (if !dismiss_stale ||
            last_push ||
            existing is Some({ dismiss_stale_approvals: false, .. }) ||
            existing is Some({ require_last_push_approval: true, .. }) {
            "; dismiss stale approvals: \{dismiss_stale}; require last push approval: \{last_push}"
          } else {
            ""
          }) +
          (if preserve_rebase ||
            existing
            is Some({ preserve_approvals_on_equivalent_rebase: true, .. }) {
            "; preserve approvals on equivalent rebase: \{preserve_rebase}"
          } else {
            ""
          }) +
          (if policy != "candidate" || policy != previous_policy {
            "; check policy: \{policy}"
          } else {
            ""
          }),
        )
      Remove => ("branch_unprotected", branch)
    }
    let _ = @repo_db.record_audit(tx, scope.id, actor.id, kind, detail)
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
  dismiss_stale_approvals? : Bool,
  require_last_push_approval? : Bool,
  preserve_approvals_on_equivalent_rebase? : Bool,
  check_policy? : String,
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
      dismiss_stale_approvals?,
      require_last_push_approval?,
      preserve_approvals_on_equivalent_rebase?,
      check_policy?,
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
      let is_protected = @store.protected_branch(
          pool,
          scope.id,
          branch.to_owned(),
        )
        is Some(_)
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
  dismiss_stale_approvals : Bool
  require_last_push_approval : Bool
  preserve_approvals_on_equivalent_rebase : Bool
  check_policy : String
}

///|
pub async fn branch_rules(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> Array[BranchRule] {
  pool.with_read_snapshot(tx => {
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
          dismiss_stale_approvals: row.dismiss_stale_approvals,
          require_last_push_approval: row.require_last_push_approval,
          preserve_approvals_on_equivalent_rebase: row.preserve_approvals_on_equivalent_rebase,
          check_policy: row.check_policy,
        }
      }
    ]
  })
}
