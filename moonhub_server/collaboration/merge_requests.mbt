///|
pub async fn refresh_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  mr : MergeRequest,
) -> MergeRequest {
  if mr.status != "open" ||
    mr.job_status == "pending" ||
    mr.job_status == "running" {
    return mr
  }
  let comparison = @gitops.compare_branches(git_dir, mr.source, mr.target)
  let mut source_changed = false
  if mr.version > 0L {
    let previous = merge_revision(pool, mr)
    source_changed = previous.source_sha != comparison.source_sha
    if previous.source_sha == comparison.source_sha &&
      previous.target_sha == comparison.target_sha &&
      previous.target_branch == mr.target {
      // Bind a pending reopen to the first observed source, even when its
      // refs are unchanged. A later push must become synchronize independently
      // of when the Pipeline worker next discovers workflows.
      pool.with_client(client => {
        client.with_transaction(tx => finish_comparison(tx, mr, "current"))
      })
      return mr
    }
  }
  let revision = prepare_merge_revision(git_dir, mr, comparison)
  pool.with_client(client => {
    client.with_transaction(tx => {
      record_merge_revision(tx, mr, revision, source_changed)
      finish_comparison(tx, mr, "current")
    })
  })
  require_merge_request(pool, scope, mr.number)
}

///|
async fn record_merge_revision(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  revision : MergeRevision,
  source_changed : Bool,
) -> Unit {
  insert_merge_revision(tx, mr, revision)
  let version = revision.version
  let _ = tx.execute(
    "UPDATE merge_request SET current_version = ?, workflow_event = CASE WHEN ? AND workflow_event_pending = 0 THEN 'synchronize' ELSE workflow_event END, workflow_event_pending = 0, checks_poll_after = 0, updated_at = datetime('now') WHERE id = ?",
    params=[version, source_changed, mr.id],
  )
  merge_activity(
    tx,
    { ..mr, version, },
    if mr.version == 0L {
      Some(mr.author_id)
    } else {
      None
    },
    if mr.version == 0L {
      "opened"
    } else {
      "updated"
    },
  )
}

///|
async fn prepare_merge_revision(
  git_dir : String,
  mr : MergeRequest,
  comparison : @gitops.Revision,
) -> MergeRevision {
  let revision = calculate_merge_revision(git_dir, mr, comparison)
  pin_merge_revision(git_dir, mr, revision)
  revision
}

///|
async fn calculate_merge_revision(
  git_dir : String,
  mr : MergeRequest,
  comparison : @gitops.Revision,
) -> MergeRevision {
  let (tree, reason) = (@gitops.merged_tree(git_dir, comparison), "") catch {
    @domain.BadRequest(message~) | @gitops.Failure(message~) => ("", message)
    err => raise err
  }
  {
    ..comparison,
    version: mr.version + 1L,
    merge_tree: tree,
    block_reason: reason,
  }
}

///|
// Keep reviewed objects reachable even after branch deletion or force-push.
async fn pin_merge_revision(
  git_dir : String,
  mr : MergeRequest,
  revision : MergeRevision,
) -> Unit {
  let tree = if revision.merge_tree.is_empty() {
    ""
  } else {
    "update refs/moonhub/mr/\{mr.id}/\{revision.version}/tree \{revision.merge_tree}\n"
  }
  ignore(
    @gitops.merge_git(
      git_dir,
      ["update-ref", "--stdin"],
      input="start\nverify refs/heads/\{mr.source} \{revision.source_sha}\nverify refs/heads/\{revision.target_branch} \{revision.target_sha}\nupdate refs/moonhub/mr/\{mr.id}/\{revision.version}/source \{revision.source_sha}\nupdate refs/moonhub/mr/\{mr.id}/\{revision.version}/target \{revision.target_sha}\n\{tree}prepare\ncommit\n",
    ),
  )
}

///|
async fn insert_merge_revision(
  tx : @database.DbTransaction,
  mr : MergeRequest,
  revision : MergeRevision,
) -> Unit {
  ignore(
    tx.execute(
      "INSERT INTO merge_revision (merge_request_id, version, target_branch, source_sha, target_sha, base_sha, merge_tree, block_reason) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
      params=[
        mr.id,
        revision.version,
        revision.target_branch,
        revision.source_sha,
        revision.target_sha,
        revision.base_sha,
        revision.merge_tree,
        revision.block_reason,
      ],
    ),
  )
}

///|
pub async fn create_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  title : String,
  description : String,
  source : String,
  target : String,
  draft : Bool,
  issue? : IssueNumber,
  authorize_checks~ : Bool = true,
) -> MergeRequest {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  let title = title.trim().to_owned()
  guard !title.is_empty() &&
    title.length() <= 200 &&
    description.length() <= 20000 else {
    raise @domain.BadRequest(
      message="title must be 1-200 characters and description at most 20000 characters",
    )
  }
  guard !@gitops.is_merge_queue_branch(source) &&
    !@gitops.is_merge_queue_branch(target) else {
    raise @domain.BadRequest(
      message="merge queue branches cannot be used in pull requests",
    )
  }
  let comparison = @gitops.compare_branches(git_dir, source, target)
  let issue_id = if issue is Some(number) {
    Some(require_issue(pool, scope, number).id)
  } else {
    None
  }
  guard comparison.source_sha != comparison.base_sha else {
    raise @domain.BadRequest(message="source branch has no new commits")
  }
  let number : Int64 = pool.with_client(client => {
    client.with_transaction(tx => {
      guard tx.query_opt(
          "SELECT id FROM merge_request WHERE repository_id = ? AND source_branch = ? AND target_branch = ? AND status = 'open'",
          params=[scope.id, source, target],
        )
        is None else {
        raise @domain.BadRequest(
          message="an open merge request already exists for these branches",
        )
      }
      let row = tx.query_one(
        "SELECT COALESCE(MAX(number), 0) + 1 AS number FROM merge_request WHERE repository_id = ?",
        params=[scope.id],
      )
      let number : Int64 = row.get_name("number")
      let id : Int64 = tx
        .query_one(
          "INSERT INTO merge_request (repository_id, number, author_id, title, description, source_branch, target_branch, draft, issue_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) RETURNING id",
          params=[
            scope.id,
            number,
            actor.id,
            title,
            description,
            source,
            target,
            draft,
            issue_id,
          ],
        )
        .get_name("id")
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(id),
        description,
      )
      number
    })
  })
  // A failed initial comparison must not leave an invisible duplicate reservation.
  errdefer @async.protect_from_cancel(() => {
    pool.with_client(client => {
      let _ = client.execute(
        "DELETE FROM merge_request WHERE repository_id = ? AND number = ? AND current_version = 0",
        params=[scope.id, number],
      )
    })
  })
  let mr = require_merge_request(pool, scope, number)
  let revision = prepare_merge_revision(git_dir, mr, comparison)
  pool.with_client(client => {
    client.with_transaction(tx => {
      record_merge_revision(tx, mr, revision, false)
      finish_comparison(tx, mr, "current")
    })
  })
  let created = require_merge_request(pool, scope, number)
  if authorize_checks {
    prepare_merge_checks(pool, scope, created, actor~)
  } else {
    prepare_merge_checks(pool, scope, created)
  }
  created
}

///|
fn require_mutable_merge(mr : MergeRequest) -> Unit raise {
  guard mr.status != "merged" else {
    raise @domain.BadRequest(message="merge request is already merged")
  }
  guard mr.job_status != "pending" && mr.job_status != "running" else {
    raise @domain.BadRequest(message="a merge is already in progress")
  }
}

///|
async fn require_merge_editor(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected : @ids.MergeEditVersion,
  closing_queued~ : Bool = false,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  guard expected == mr.edit_version else {
    raise @domain.StaleVersion(
      message="merge request changed; reload before saving",
    )
  }
  if !closing_queued {
    require_mutable_merge(mr)
  }
  guard actor.id == mr.author_id ||
    @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(
      message="only the author or a team administrator may edit this merge request",
    )
  }
}

///|
// Call under the repository write lock. Target and metadata changes commit as
// one revision; API/MCP writes never grant check execution permission.
pub async fn update_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  title : String,
  description : String,
  target : String,
  expected : @ids.MergeEditVersion,
  authorize_checks~ : Bool = false,
) -> Unit {
  let current = require_merge_request(pool, scope, mr.number)
  require_merge_editor(pool, scope, actor, current, expected)
  if target == current.target {
    if title != current.title || description != current.description {
      edit_merge_request(
        pool,
        scope,
        actor,
        current,
        Edit(title, description),
        expected~,
      )
    }
    return
  }
  guard current.status == "open" else {
    raise @domain.BadRequest(
      message="only open merge requests can change target branch",
    )
  }
  let title = title.trim().to_owned()
  guard !title.is_empty() &&
    title.length() <= 200 &&
    description.length() <= 20000 else {
    raise @domain.BadRequest(message="invalid title or description length")
  }
  guard !@gitops.is_merge_queue_branch(target) else {
    raise @domain.BadRequest(
      message="merge queue branches cannot be used in pull requests",
    )
  }
  let comparison = @gitops.compare_branches(git_dir, current.source, target)
  guard comparison.source_sha != comparison.base_sha else {
    raise @domain.BadRequest(message="source branch has no new commits")
  }
  let previous = merge_revision(pool, current)
  let (tree, reason) = (@gitops.merged_tree(git_dir, comparison), "") catch {
    @domain.BadRequest(message~) | @gitops.Failure(message~) => ("", message)
    err => raise err
  }
  let version = current.version + 1L
  let revision = {
    ..comparison,
    version,
    merge_tree: tree,
    block_reason: reason,
  }
  pin_merge_revision(git_dir, current, revision)
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard tx.query_opt(
          "SELECT id FROM merge_request WHERE repository_id = ? AND source_branch = ? AND target_branch = ? AND status = 'open' AND id <> ?",
          params=[scope.id, current.source, target, current.id],
        )
        is None else {
        raise @domain.BadRequest(
          message="another open merge request already uses these branches",
        )
      }
      let changed = tx.execute(
        "UPDATE merge_request SET target_branch = ?, title = ?, description = ?, current_version = ?, edit_version = edit_version + 1, check_generation = check_generation + 1, checks_poll_after = 0, reviews_poll_after = 0, workflow_event = CASE WHEN ? AND workflow_event_pending = 0 THEN 'synchronize' ELSE workflow_event END, workflow_event_pending = 0, updated_at = datetime('now') WHERE id = ? AND edit_version = ? AND current_version = ? AND status = 'open' AND NOT EXISTS (SELECT 1 FROM merge_job WHERE merge_request_id = ? AND status IN ('pending', 'running'))",
        params=[
          target,
          title,
          description,
          version,
          previous.source_sha != comparison.source_sha,
          current.id,
          expected,
          current.version,
          current.id,
        ],
      )
      guard changed == 1 else {
        raise @domain.StaleVersion(
          message="merge request changed; reload before saving",
        )
      }
      insert_merge_revision(tx, current, revision)
      finish_comparison(tx, current, "current")
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(current.id),
        description,
      )
      merge_activity(
        tx,
        { ..current, target, version, },
        Some(actor.id),
        "retargeted",
        body="Changed target branch from `\{current.target}` to `\{target}`.",
      )
    })
  })
  let updated = require_merge_request(pool, scope, current.number)
  if authorize_checks {
    prepare_merge_checks(pool, scope, updated, actor~)
  } else {
    prepare_merge_checks(pool, scope, updated)
  }
}

///|
pub(all) enum MergeEdit {
  Edit(String, String)
  Close
  Draft
  Activate(MergeActivation)
}

///|
pub(all) enum MergeActivation {
  MarkReady
  Reopen
}

///|
pub async fn edit_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  action : MergeEdit,
  expected? : @ids.MergeEditVersion,
) -> Unit {
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let expected = expected.unwrap_or(mr.edit_version)
  let mr = require_merge_request(pool, scope, mr.number)
  let queue_entry : Int64? = if action is (Close | Draft) &&
    mr.job_status == "pending" {
    pool.with_client(client => {
      client
      .query_opt(
        "SELECT q.id FROM merge_queue_entry q JOIN merge_job j ON j.merge_request_id = q.merge_request_id WHERE q.merge_request_id = ? AND q.active = 1 AND j.result_sha IS NULL",
        params=[mr.id],
      )
      .map(row => row.get_name("id"))
    })
  } else {
    None
  }
  require_merge_editor(
    pool,
    scope,
    actor,
    mr,
    expected,
    closing_queued=queue_entry is Some(_),
  )
  pool.with_client(client => {
    client.with_transaction(tx => {
      if queue_entry is Some(entry) {
        withdraw_queue_entry(
          tx,
          mr,
          entry,
          actor.id,
          "Removed from the merge queue.",
          dequeued=true,
        )
      }
      write_merge_request_edit(tx, scope, actor, mr, action)
    })
  })
}

///|
// Call under the repository write lock. Validate and pin the comparison before
// changing status, then commit the state change and its revision together.
pub async fn activate_merge_request(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  expected : @ids.MergeEditVersion,
  activation : MergeActivation,
) -> MergeRequest {
  require_merge_editor(pool, scope, actor, mr, expected)
  let comparison = @gitops.compare_branches(git_dir, mr.source, mr.target)
  let previous = if mr.version > 0L {
    Some(merge_revision(pool, mr))
  } else {
    None
  }
  let revision = match previous {
    Some(value) if value.source_sha == comparison.source_sha &&
      value.target_sha == comparison.target_sha &&
      value.target_branch == comparison.target_branch => None
    _ => Some(prepare_merge_revision(git_dir, mr, comparison))
  }
  require_merge_editor(pool, scope, actor, mr, expected)
  pool.with_client(client => {
    client.with_transaction(tx => {
      write_merge_request_edit(tx, scope, actor, mr, Activate(activation))
      if revision is Some(revision) {
        record_merge_revision(
          tx,
          mr,
          revision,
          previous is Some(previous) &&
          previous.source_sha != comparison.source_sha,
        )
      }
      finish_comparison(tx, mr, "current")
    })
  })
  require_merge_request(pool, scope, mr.number)
}

///|
async fn write_merge_request_edit(
  tx : @database.DbTransaction,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  action : MergeEdit,
) -> Unit {
  match action {
    Edit(title, description) => {
      let title = title.trim().to_owned()
      guard !title.is_empty() &&
        title.length() <= 200 &&
        description.length() <= 20000 else {
        raise @domain.BadRequest(message="invalid title or description length")
      }
      let _ = tx.execute(
        "UPDATE merge_request SET title = ?, description = ?, updated_at = datetime('now') WHERE id = ?",
        params=[title, description, mr.id],
      )
      @attachments.replace_references(
        tx,
        scope.id,
        actor.id,
        MergeRequest(mr.id),
        description,
      )
    }
    Draft | Activate(MarkReady) => {
      guard mr.status == "open" && mr.draft == (action is Activate(MarkReady)) else {
        raise @domain.BadRequest(
          message="merge request is not in the expected draft state",
        )
      }
      let _ = tx.execute(
        "UPDATE merge_request SET draft = ?, updated_at = datetime('now') WHERE id = ?",
        params=[action is Draft, mr.id],
      )
    }
    Close | Activate(Reopen) => {
      guard mr.status == (if action is Close { "open" } else { "closed" }) else {
        raise @domain.BadRequest(
          message="merge request is not in the expected open or closed state",
        )
      }
      if action is Activate(Reopen) {
        guard tx.query_opt(
            "SELECT id FROM merge_request WHERE repository_id = ? AND source_branch = ? AND target_branch = ? AND status = 'open' AND id <> ?",
            params=[scope.id, mr.source, mr.target, mr.id],
          )
          is None else {
          raise @domain.BadRequest(
            message="another open merge request already uses these branches",
          )
        }
      }
      let _ = tx.execute(
        "UPDATE merge_request SET status = ?, updated_at = datetime('now') WHERE id = ?",
        params=[if action is Close { "closed" } else { "open" }, mr.id],
      )
      // Reopening or changing draft status must not reactivate old approvals.
      let _ = tx.execute(
        "DELETE FROM merge_review WHERE merge_request_id = ? AND decision = 'approved'",
        params=[mr.id],
      )
    }
  }
  let _ = tx.execute(
    "UPDATE merge_request SET edit_version = edit_version + 1 WHERE id = ?",
    params=[mr.id],
  )
  if action is (Draft | Activate(MarkReady)) {
    let _ = tx.execute(
      "DELETE FROM merge_review WHERE merge_request_id = ? AND decision = 'approved'",
      params=[mr.id],
    )
  }
  if !(action is Edit(_, _)) {
    ignore(
      tx.execute(
        "UPDATE merge_request SET check_generation = check_generation + 1, checks_poll_after = 0 WHERE id = ?",
        params=[mr.id],
      ),
    )
  }
  if action is Activate(Reopen) {
    ignore(
      tx.execute(
        "UPDATE merge_request SET workflow_event = 'reopened', workflow_event_pending = 1 WHERE id = ?",
        params=[mr.id],
      ),
    )
  }
  merge_activity(
    tx,
    mr,
    Some(actor.id),
    match action {
      Edit(_, _) => "edit"
      Close => "close"
      Draft => "draft"
      Activate(MarkReady) => "ready"
      Activate(Reopen) => "reopen"
    },
  )
}

///|
pub(all) enum MergeReview {
  Approve(String)
  RequestChanges(String)
  Withdraw(String)
  Comment(String)
}

///|
pub async fn submit_merge_review(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  version : Int64,
  review : MergeReview,
) -> Unit {
  let (decision, body) = match review {
    Approve(text) => ("approved", text)
    RequestChanges(text) => ("changes_requested", text)
    Withdraw(text) => ("withdrawn", text)
    Comment(text) => ("comment", text)
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let allowed = tx.query_opt(
          "SELECT u.id FROM \"user\" AS u JOIN repository AS r ON r.id = ? LEFT JOIN team_member AS tm ON tm.team_id = r.team_id AND tm.user_id = u.id WHERE u.id = ? AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin', 'member'))",
          params=[mr.repository_id, actor.id],
        )
        is Some(_)
      guard allowed else {
        raise @domain.Forbidden(
          message="repository contributor access required",
        )
      }
      let mr = MergeRequest::from_row(
        tx.query_one(
          "\{merge_request_select} WHERE m.repository_id = ? AND m.id = ? FOR UPDATE OF m",
          params=[mr.repository_id, mr.id],
        ),
      )
      guard body.length() <= 20000 else {
        raise @domain.BadRequest(message="comment is too long")
      }
      guard version == mr.version else {
        raise @domain.StaleVersion(
          message="the branches changed; reload and review the current version",
        )
      }
      if review is Comment(_) {
        guard !body.trim().is_empty() else {
          raise @domain.BadRequest(message="comment cannot be empty")
        }
      } else {
        require_mutable_merge(mr)
        guard mr.status == "open" && !mr.draft else {
          raise @domain.BadRequest(
            message="only open, ready merge requests can be reviewed",
          )
        }
        guard actor.id != mr.author_id ||
          (
            review is Approve(_) &&
            tx.query_opt(
              "SELECT branch FROM branch_rule WHERE repository_id = ? AND branch = ? AND allow_self_approval = 1",
              params=[mr.repository_id, mr.target],
            )
            is Some(_)
          ) else {
          raise @domain.Forbidden(
            message="authors may only approve when self approval is enabled for the target branch",
          )
        }
        let _ = tx.execute(
          "INSERT INTO merge_review (merge_request_id, user_id, version, decision) VALUES (?, ?, ?, ?) ON CONFLICT (merge_request_id, user_id) DO UPDATE SET version = excluded.version, decision = excluded.decision",
          params=[mr.id, actor.id, version, decision],
        )
      }
      merge_activity(tx, mr, Some(actor.id), decision, body~)
    })
  })
}

///|
pub async fn merge_review_counts(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
) -> (Int64, Int64) {
  pool.with_client(client => {
    let rows = client.query_all(
      "SELECT r.decision FROM merge_review AS r JOIN \"user\" AS u ON u.id = r.user_id LEFT JOIN team_member AS tm ON tm.user_id = u.id AND tm.team_id = ? WHERE r.merge_request_id = ? AND r.version = ? AND (u.id <> ? OR (r.decision = 'approved' AND EXISTS (SELECT 1 FROM branch_rule b WHERE b.repository_id = ? AND b.branch = ? AND b.allow_self_approval = 1))) AND u.status = 'active' AND (u.is_site_admin = 1 OR tm.role IN ('owner', 'admin', 'member'))",
      params=[
        scope.team_id,
        mr.id,
        mr.version,
        mr.author_id,
        mr.repository_id,
        mr.target,
      ],
    )
    let mut approved = 0L
    let mut blocked = 0L
    for row in rows {
      let decision : String = row.get_name("decision")
      if decision == "approved" {
        approved += 1L
      }
      if decision == "changes_requested" {
        blocked += 1L
      }
    }
    (approved, blocked)
  })
}

///|
// Only the target branch's current protection policy can permit author approval.
pub async fn merge_self_approval_allowed(
  pool : @database.Database,
  mr : MergeRequest,
) -> Bool {
  pool.with_client(client => {
    client.query_opt(
      "SELECT branch FROM branch_rule WHERE repository_id = ? AND branch = ? AND allow_self_approval = 1",
      params=[mr.repository_id, mr.target],
    )
    is Some(_)
  })
}

///|
pub async fn required_merge_approvals(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  branch : String,
) -> Int64 {
  pool.with_client(client => {
    if client.query_opt(
        "SELECT required_approvals FROM branch_rule WHERE repository_id = ? AND branch = ?",
        params=[scope.id, branch],
      )
      is Some(row) {
      row.get_name("required_approvals")
    } else {
      0L
    }
  })
}

///|
pub async fn merge_blocker(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  revision : MergeRevision,
) -> String {
  match merge_readiness(pool, scope, mr, Some(revision)) {
    Ready => ""
    Waiting(_, message) | Blocked(_, message) => message
  }
}

///|
/// Report the background comparison state alongside the saved revision.
pub fn merge_comparison_status(mr : MergeRequest) -> String {
  if mr.status != "open" {
    "current"
  } else if mr.comparison_requested != mr.comparison_processed {
    "pending"
  } else {
    mr.comparison_state
  }
}

///|
/// Called under the repository write lock before a version-bound decision.
pub async fn require_current_merge_comparison(
  pool : @database.Database,
  git_dir : String,
  mr : MergeRequest,
  expected : Int64,
) -> Unit {
  guard mr.version > 0L && expected == mr.version else {
    raise @domain.StaleVersion(
      message="the branches changed; reload and review the current version",
    )
  }
  if mr.status != "open" {
    return
  }
  let revision = merge_revision(pool, mr)
  let heads = @gitops.branch_shas(git_dir, [mr.source, mr.target])
  let source = heads.get(mr.source)
  let target = heads.get(mr.target)
  guard source == Some(revision.source_sha) &&
    target == Some(revision.target_sha) &&
    revision.target_branch == mr.target else {
    pool.with_client(client => {
      ignore(
        client.execute(
          "UPDATE merge_request SET comparison_requested = MAX(comparison_requested, comparison_processed + 1), comparison_poll_after = 0 WHERE id = ? AND status = 'open'",
          params=[mr.id],
        ),
      )
    })
    if source is None || target is None {
      let branch = if source is None { mr.source } else { mr.target }
      raise @domain.BadRequest(
        message="branch '\{branch}' is missing or has no commits",
      )
    }
    raise @domain.StaleVersion(
      message="the branches changed; reload and review the current version",
    )
  }
}

///|
async fn merge_readiness(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  mr : MergeRequest,
  revision : MergeRevision?,
) -> MergeReadiness {
  if mr.status != "open" {
    return Blocked("mr_" + mr.status, "Merge request is \{mr.status}.")
  }
  if mr.draft {
    return Blocked("draft", "Draft: mark ready before merging.")
  }
  match merge_comparison_status(mr) {
    "pending" =>
      return Waiting("comparison_pending", "Updating branch comparison.")
    "branches_unavailable" =>
      return Blocked("comparison_unavailable", "Branches are unavailable.")
    "comparison_unavailable" =>
      return Blocked(
        "comparison_unavailable", "Cannot compare the current branches.",
      )
    _ => ()
  }
  guard revision is Some(revision) else {
    return Waiting("comparison_pending", "Waiting for the branch comparison.")
  }
  if !revision.block_reason.is_empty() {
    return Blocked("comparison_blocked", revision.block_reason)
  }
  let (approved, blocked) = merge_review_counts(pool, scope, mr)
  if blocked > 0L {
    return Blocked(
      "changes_requested", "Changes have been requested for this version.",
    )
  }
  let required = required_merge_approvals(pool, scope, mr.target)
  if approved < required {
    let reason = if merge_self_approval_allowed(pool, mr) {
      "Waiting for \{required} approval. Author approval is allowed."
    } else {
      "Waiting for \{required} approval from another team member."
    }
    return Blocked("review_required", reason)
  }
  merge_checks_readiness(pool, scope, mr)
}

///|
pub async fn enqueue_merge(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  mr : MergeRequest,
  version : Int64,
  edit_version~ : @ids.MergeEditVersion? = None,
  jump_queue~ : Bool = false,
  authorize_queue_checks~ : Bool = false,
) -> Unit {
  @repository.authorize_repository(pool, actor, scope.repo, @repository.Write)
  guard mr.repository_id == scope.id else {
    raise @domain.NotFound(message="merge request not found")
  }
  let mr = require_merge_request(pool, scope, mr.number)
  require_mutable_merge(mr)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="team owner or admin required to merge")
  }
  guard version == mr.version else {
    raise @domain.StaleVersion(
      message="branches changed; review the current version before merging",
    )
  }
  // Description changes do not create a code revision. Bind issue-closing
  // side effects to metadata the merger explicitly observed, including clients
  // that inspected an MR before its first closing directive was added.
  if edit_version is Some(expected) {
    guard expected == mr.edit_version else {
      raise @domain.StaleVersion(
        message="merge request metadata changed; reload closing_issue_numbers and edit_version before merging",
      )
    }
  } else if !closing_issue_numbers(mr.description).is_empty() {
    raise @domain.BadRequest(
      message="edit_version is required to confirm closing_issue_numbers before merging",
    )
  }
  let revision = merge_revision(pool, mr)
  let blocked = merge_blocker(pool, scope, mr, revision)
  guard blocked.is_empty() else { raise @domain.BadRequest(message=blocked) }
  if merge_queue_policy(pool, scope.id, mr.target) is Some(_) {
    prepare_merge_checks(
      pool,
      scope,
      mr,
      actor?=if authorize_queue_checks { Some(actor) } else { None },
    )
  }
  pool.with_client(client => {
    client.with_transaction(tx => {
      let queued = tx.query_opt(
          "SELECT branch FROM branch_rule WHERE repository_id = ? AND branch = ? AND merge_queue = 1",
          params=[scope.id, mr.target],
        )
        is Some(_)
      guard !jump_queue || queued else {
        raise @domain.BadRequest(
          message="the target branch does not have a merge queue",
        )
      }
      let changed = tx.execute(
        "INSERT INTO merge_job (merge_request_id, actor_id, version) VALUES (?, ?, ?) ON CONFLICT (merge_request_id) DO UPDATE SET actor_id = excluded.actor_id, version = excluded.version, status = 'pending', result_sha = NULL, last_error = NULL, updated_at = datetime('now') WHERE merge_job.status = 'failed'",
        params=[mr.id, actor.id, mr.version],
      )
      guard changed == 1 else {
        raise @domain.BadRequest(message="a merge is already in progress")
      }
      if queued {
        guard queue_execution_approved(
          tx.reader(),
          scope.team_id,
          mr,
          revision.source_sha,
        ) else {
          raise @domain.Forbidden(
            message="Approve checks for the current source before adding this pull request to the merge queue.",
          )
        }
        let priority : Int64 = if jump_queue {
          let previous : Int64 = tx
            .query_one(
              "SELECT COALESCE(MIN(q.priority), 0) AS priority FROM merge_queue_entry q JOIN merge_request m ON m.id = q.merge_request_id WHERE m.repository_id = ? AND m.target_branch = ? AND q.active = 1",
              params=[scope.id, mr.target],
            )
            .get_name("priority")
          invalidate_queue_groups(tx, scope.id, mr.target)
          previous - 1L
        } else {
          0L
        }
        ignore(
          tx.execute(
            "INSERT INTO merge_queue_entry (merge_request_id, priority) VALUES (?, ?)",
            params=[mr.id, priority],
          ),
        )
      }
      merge_activity(tx, mr, Some(actor.id), "merge_queued")
    })
  })
}
