///|
pub(all) struct RetentionPolicy {
  log_retention_days : Int64?
  archive_retention_days : Int64?
  ref_retention_days : Int64?
}

///|
pub(all) struct ProtectedRetentionItem {
  kind : String
  reference : String
  reason : String
}

///|
pub(all) struct RetentionRefCandidate {
  kind : String
  ref_name : String
  oid : String
  size : Int64
  run_id : Int64?
}

///|
pub(all) struct RetentionUsage {
  completed_runs : Int64
  active_runs : Int64
  log_bytes : Int64
  reclaimable_log_bytes : Int64
  reclaimable_log_attempts : Int64
  pipeline_pin_refs : Int64
  source_archive_refs : Int64
  push_event_refs : Int64
  push_base_refs : Int64
  archive_logical_bytes : Int64
  archive_quota_bytes : Int64
  archive_remaining_bytes : Int64
  reclaimable_archive_bytes : Int64
  reclaimable_archive_refs : Int64
  reclaimable_pipeline_pin_refs : Int64
  reclaimable_push_event_refs : Int64
  pending_journal_items : Int64
  protected_items : Array[ProtectedRetentionItem]
  reclaimable_refs : Array[RetentionRefCandidate]
  quota_note : String
}

///|
pub(all) struct RetentionCleanupResult {
  expired_log_attempts : Int64
  reclaimed_log_bytes : Int64
  journaled_refs : Int64
  deleted_refs : Int32
  pending_journal_items : Int64
}

///|
fn validate_retention_days(days : Int64?, label : String) -> Unit raise {
  if days is Some(value) {
    guard value >= 1L && value <= 3650L else {
      raise @domain.BadRequest(
        message="\{label} retention days must be between 1 and 3650",
      )
    }
  }
}

///|
pub async fn repository_retention_policy(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
) -> RetentionPolicy {
  match @queries.load_retention_policy(pool, scope.id) {
    Some(row) =>
      {
        log_retention_days: row.log_retention_days,
        archive_retention_days: row.archive_retention_days,
        ref_retention_days: row.ref_retention_days,
      }
    None =>
      {
        log_retention_days: None,
        archive_retention_days: None,
        ref_retention_days: None,
      }
  }
}

///|
pub async fn update_repository_retention_policy(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  actor : @domain.CurrentUser,
  policy : RetentionPolicy,
) -> Unit {
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="repository manager access required")
  }
  validate_retention_days(policy.log_retention_days, "Log")
  validate_retention_days(policy.archive_retention_days, "Saved source archive")
  validate_retention_days(policy.ref_retention_days, "Git ref")
  pool.with_transaction(tx => {
    @queries.save_retention_policy(
      tx,
      scope.id,
      policy.log_retention_days,
      policy.archive_retention_days,
      policy.ref_retention_days,
      actor.id,
    )
  })
}

///|
priv struct GitRefEntry {
  oid : String
  size : Int64
  ref_name : String
}

///|
async fn list_moonhub_git_refs(git_dir : String) -> Array[GitRefEntry] {
  let entries : Array[GitRefEntry] = []
  @async.with_task_group(group => {
    let (reader, stdout) = @process.read_from_process()
    defer reader.close()
    let child = @process.spawn(
      group,
      "git",
      @gitops.git_args(
        git_dir,
        [
          "for-each-ref", "--format=%(objectname) %(objectsize) %(refname)", "refs/moonhub/",
        ],
        object_mode=RawObjects,
      ),
      inherit_env=false,
      extra_env=archive_git_env(git_dir),
      stdin=@process.redirect_from_file("/dev/null"),
      stdout~,
      stderr=@process.redirect_to_file("/dev/null"),
      cancel_handler=@process.hard_cancel(),
    )
    while reader.read_until("\n") is Some(line) {
      let trimmed = line.trim().to_owned()
      if trimmed.is_empty() {
        continue
      }
      if trimmed.split(" ").collect() is [oid, size_str, ref_name] {
        let size = @string.parse_int64(size_str.to_owned()) catch { _ => 0L }
        entries.push({
          oid: oid.to_owned(),
          size,
          ref_name: ref_name.to_owned(),
        })
      }
    }
    guard child.wait() == 0 else {
      raise @domain.BadRequest(message="failed to inspect repository refs")
    }
  })
  entries
}

///|
/// Compute a strictly read-only usage report and cleanup preview for a repository.
/// Makes zero Git or database changes. Shared archive blobs are counted as
/// reclaimable only when every live archive ref pointing to that blob would be removed.
pub async fn inspect_repository_retention(
  pool : @database.Database,
  scope : @repository.RepositoryScope,
  git_dir : String,
  policy : RetentionPolicy,
  now_utc? : String,
  archive_limit~ : Int64 = repository_source_archive_limit,
) -> RetentionUsage {
  validate_retention_days(policy.log_retention_days, "Log")
  validate_retention_days(policy.archive_retention_days, "Saved source archive")
  validate_retention_days(policy.ref_retention_days, "Git ref")
  let log_cutoff : String? = match policy.log_retention_days {
    Some(days) => Some(@queries.utc_cutoff_before_days(pool, days, now_utc?))
    None => None
  }
  let archive_cutoff : String? = match policy.archive_retention_days {
    Some(days) => Some(@queries.utc_cutoff_before_days(pool, days, now_utc?))
    None => None
  }
  let ref_cutoff : String? = match policy.ref_retention_days {
    Some(days) => Some(@queries.utc_cutoff_before_days(pool, days, now_utc?))
    None => None
  }
  let runs = @queries.list_retention_runs(pool, scope.id)
  let events = @queries.list_retention_ref_events(pool, scope.id)
  let git_refs = list_moonhub_git_refs(git_dir)
  let pending_journal_items = @queries.count_ref_garbage(pool, scope.id)

  let mut completed_runs = 0L
  let mut active_runs = 0L
  let mut log_bytes = 0L
  let mut reclaimable_log_bytes = 0L
  let mut reclaimable_log_attempts = 0L
  let run_by_pin : Map[String, @queries.RetentionRunRow] = Map([])
  for run in runs {
    run_by_pin[run.source_ref] = run
    log_bytes += run.log_bytes
    if run.status == "completed" {
      completed_runs += 1L
      if log_cutoff is Some(cutoff) && run.updated_at <= cutoff {
        reclaimable_log_bytes += run.log_bytes
        reclaimable_log_attempts += run.unexpired_log_attempts
      }
    } else {
      active_runs += 1L
    }
  }
  let event_by_id : Map[Int64, @queries.RetentionRefEventRow] = Map([])
  for event in events {
    event_by_id[event.id] = event
  }

  let mut pipeline_pin_refs = 0L
  let mut source_archive_refs = 0L
  let mut push_event_refs = 0L
  let mut push_base_refs = 0L

  // Deduplicated live archive blobs and reference counts so shared blobs are
  // counted as reclaimable ONLY when all live refs pointing to them are removed.
  let archive_blob_size : Map[String, Int64] = Map([])
  let archive_blob_live_refs : Map[String, Int64] = Map([])
  let archive_blob_reclaim_refs : Map[String, Int64] = Map([])
  let retained_archive_pins : Set[String] = Set([])

  let protected_items : Array[ProtectedRetentionItem] = []
  let reclaimable_refs : Array[RetentionRefCandidate] = []
  let mut reclaimable_archive_refs = 0L
  let mut reclaimable_pipeline_pin_refs = 0L
  let mut reclaimable_push_event_refs = 0L

  // Pass 1: evaluate saved source archives first so we know which pipeline pins
  // still have retained archives depending on them.
  for entry in git_refs {
    if entry.ref_name.strip_prefix("refs/moonhub/source-archives/")
      is Some(suffix) {
      source_archive_refs += 1L
      let pin = "refs/moonhub/pipelines/" + suffix.to_owned()
      archive_blob_size[entry.oid] = entry.size
      archive_blob_live_refs[entry.oid] = archive_blob_live_refs
        .get(entry.oid)
        .unwrap_or(0L) +
        1L
      match run_by_pin.get(pin) {
        None => {
          reclaimable_archive_refs += 1L
          archive_blob_reclaim_refs[entry.oid] = archive_blob_reclaim_refs
            .get(entry.oid)
            .unwrap_or(0L) +
            1L
          reclaimable_refs.push({
            kind: "source_archive",
            ref_name: entry.ref_name,
            oid: entry.oid,
            size: entry.size,
            run_id: None,
          })
        }
        Some(run) =>
          if run.status != "completed" {
            retained_archive_pins.insert(pin)
            protected_items.push({
              kind: "source_archive",
              reference: entry.ref_name,
              reason: "active run #\{run.number} (\{run.status})",
            })
          } else if run.protected_merge_check {
            retained_archive_pins.insert(pin)
            protected_items.push({
              kind: "source_archive",
              reference: entry.ref_name,
              reason: "referenced by open pull request merge check (run #\{run.number})",
            })
          } else if run.protected_reuse {
            retained_archive_pins.insert(pin)
            protected_items.push({
              kind: "source_archive",
              reference: entry.ref_name,
              reason: "referenced by active rerun or reused job (run #\{run.number})",
            })
          } else if archive_cutoff is Some(cutoff) && run.updated_at <= cutoff {
            reclaimable_archive_refs += 1L
            archive_blob_reclaim_refs[entry.oid] = archive_blob_reclaim_refs
              .get(entry.oid)
              .unwrap_or(0L) +
              1L
            reclaimable_refs.push({
              kind: "source_archive",
              ref_name: entry.ref_name,
              oid: entry.oid,
              size: entry.size,
              run_id: Some(run.id),
            })
          } else {
            retained_archive_pins.insert(pin)
            protected_items.push({
              kind: "source_archive",
              reference: entry.ref_name,
              reason: "within saved source archive retention period (run #\{run.number})",
            })
          }
      }
    }
  }

  // Pass 2: evaluate pipeline pins and push-event recovery refs.
  for entry in git_refs {
    if entry.ref_name.has_prefix("refs/moonhub/pipelines/") {
      pipeline_pin_refs += 1L
      match run_by_pin.get(entry.ref_name) {
        None => {
          reclaimable_pipeline_pin_refs += 1L
          reclaimable_refs.push({
            kind: "pipeline_pin",
            ref_name: entry.ref_name,
            oid: entry.oid,
            size: entry.size,
            run_id: None,
          })
        }
        Some(run) =>
          if run.status != "completed" {
            protected_items.push({
              kind: "pipeline_pin",
              reference: entry.ref_name,
              reason: "active run #\{run.number} (\{run.status})",
            })
          } else if run.protected_merge_check {
            protected_items.push({
              kind: "pipeline_pin",
              reference: entry.ref_name,
              reason: "referenced by open pull request merge check (run #\{run.number})",
            })
          } else if run.protected_reuse {
            protected_items.push({
              kind: "pipeline_pin",
              reference: entry.ref_name,
              reason: "referenced by active rerun or reused job (run #\{run.number})",
            })
          } else if retained_archive_pins.contains(entry.ref_name) {
            protected_items.push({
              kind: "pipeline_pin",
              reference: entry.ref_name,
              reason: "paired with retained saved source archive (run #\{run.number})",
            })
          } else if ref_cutoff is Some(cutoff) && run.updated_at <= cutoff {
            reclaimable_pipeline_pin_refs += 1L
            reclaimable_refs.push({
              kind: "pipeline_pin",
              ref_name: entry.ref_name,
              oid: entry.oid,
              size: entry.size,
              run_id: Some(run.id),
            })
          } else {
            protected_items.push({
              kind: "pipeline_pin",
              reference: entry.ref_name,
              reason: "within Git ref retention period (run #\{run.number})",
            })
          }
      }
    } else if entry.ref_name.strip_prefix("refs/moonhub/push-events/")
      is Some(id_str) {
      push_event_refs += 1L
      let event_id = Some(@string.parse_int64(id_str.to_owned())) catch {
        _ => None
      }
      match event_id.bind(id => event_by_id.get(id)) {
        None => {
          reclaimable_push_event_refs += 1L
          reclaimable_refs.push({
            kind: "push_event",
            ref_name: entry.ref_name,
            oid: entry.oid,
            size: entry.size,
            run_id: None,
          })
        }
        Some(ev) =>
          if ev.state != "processed" && ev.state != "aborted" {
            protected_items.push({
              kind: "push_event",
              reference: entry.ref_name,
              reason: "pending push event recovery (state: \{ev.state})",
            })
          } else if ref_cutoff is Some(cutoff) && ev.created_at <= cutoff {
            reclaimable_push_event_refs += 1L
            reclaimable_refs.push({
              kind: "push_event",
              ref_name: entry.ref_name,
              oid: entry.oid,
              size: entry.size,
              run_id: None,
            })
          } else {
            protected_items.push({
              kind: "push_event",
              reference: entry.ref_name,
              reason: "within Git ref retention period (processed event #\{ev.id})",
            })
          }
      }
    } else if entry.ref_name.strip_prefix("refs/moonhub/push-bases/")
      is Some(id_str) {
      push_base_refs += 1L
      let event_id = Some(@string.parse_int64(id_str.to_owned())) catch {
        _ => None
      }
      match event_id.bind(id => event_by_id.get(id)) {
        None => {
          reclaimable_push_event_refs += 1L
          reclaimable_refs.push({
            kind: "push_base",
            ref_name: entry.ref_name,
            oid: entry.oid,
            size: entry.size,
            run_id: None,
          })
        }
        Some(ev) =>
          if ev.state != "processed" && ev.state != "aborted" {
            protected_items.push({
              kind: "push_base",
              reference: entry.ref_name,
              reason: "pending push event base recovery (state: \{ev.state})",
            })
          } else if ref_cutoff is Some(cutoff) && ev.created_at <= cutoff {
            reclaimable_push_event_refs += 1L
            reclaimable_refs.push({
              kind: "push_base",
              ref_name: entry.ref_name,
              oid: entry.oid,
              size: entry.size,
              run_id: None,
            })
          } else {
            protected_items.push({
              kind: "push_base",
              reference: entry.ref_name,
              reason: "within Git ref retention period (processed event #\{ev.id})",
            })
          }
      }
    } else if entry.ref_name.strip_prefix("refs/moonhub/archive-metadata/")
      is Some(suffix) {
      let pin = "refs/moonhub/pipelines/" + suffix.to_owned()
      if !retained_archive_pins.contains(pin) {
        let run_id = run_by_pin.get(pin).map(run => run.id)
        reclaimable_refs.push({
          kind: "archive_metadata",
          ref_name: entry.ref_name,
          oid: entry.oid,
          size: entry.size,
          run_id,
        })
      }
    }
  }

  let mut archive_logical_bytes = 0L
  let mut reclaimable_archive_bytes = 0L
  for oid, size in archive_blob_size {
    archive_logical_bytes += size
    let live = archive_blob_live_refs.get(oid).unwrap_or(0L)
    let removing = archive_blob_reclaim_refs.get(oid).unwrap_or(0L)
    // Count a shared blob as reclaimable ONLY when its last live ref is removed.
    if live > 0L && removing >= live {
      reclaimable_archive_bytes += size
    }
  }
  let archive_remaining_bytes = if archive_logical_bytes >= archive_limit {
    0L
  } else {
    archive_limit - archive_logical_bytes
  }
  {
    completed_runs,
    active_runs,
    log_bytes,
    reclaimable_log_bytes,
    reclaimable_log_attempts,
    pipeline_pin_refs,
    source_archive_refs,
    push_event_refs,
    push_base_refs,
    archive_logical_bytes,
    archive_quota_bytes: archive_limit,
    archive_remaining_bytes,
    reclaimable_archive_bytes,
    reclaimable_archive_refs,
    reclaimable_pipeline_pin_refs,
    reclaimable_push_event_refs,
    pending_journal_items,
    protected_items,
    reclaimable_refs,
    quota_note: "Saved source archive quota tracks deduplicated logical blob bytes separately from disk space; removed Git objects may remain reachable elsewhere or await Git garbage collection.",
  }
}

///|
async fn resolve_ref_oid(git_dir : String, ref_name : String) -> String? {
  match
    @gitops.merge_git_command(git_dir, [
      "rev-parse", "--verify", "--quiet", "--end-of-options", ref_name,
    ]) {
    (0, raw) => {
      let id = raw.trim().to_owned()
      guard @gitops.valid_commit_sha(id) else {
        raise @domain.BadRequest(message="invalid object id at ref \{ref_name}")
      }
      Some(id)
    }
    (1, _) => None
    (_, output) =>
      raise @domain.BadRequest(
        message="git rev-parse \{ref_name} failed: \{output.trim()}",
      )
  }
}

///|
async fn default_compare_and_delete_ref(
  git_dir : String,
  ref_name : String,
  expected_oid : String,
) -> Unit {
  let (code, output) = @gitops.merge_git_command(git_dir, [
    "update-ref", "--no-deref", "-d", ref_name, expected_oid,
  ])
  guard code == 0 else {
    raise @domain.BadRequest(
      message="git update-ref -d \{ref_name} failed: \{output.trim()}",
    )
  }
}

///|
/// Execute due journaled Git ref deletions safely: acquires the repository
/// write lock, rechecks repository ownership and protection invariants, verifies
/// the ref still points to `expected_oid` (never deleting replacement refs), and
/// retries transient Git failures via `repository_ref_garbage`.
pub async fn process_repository_ref_garbage(
  pool : @database.Database,
  root : String,
  repository_id? : @domain.RepositoryId,
  delete_ref~ : async (String, String, String) -> Unit = default_compare_and_delete_ref,
  retry_delay_seconds~ : Int64 = 15L,
) -> Int32 {
  let rows = @queries.list_due_ref_garbage(pool, repository_id)
  let mut deleted = 0
  for row in rows {
    try {
      let repo : @domain.RepoId = { owner: row.owner, name: row.name, }
      guard @repository.try_repository_write_lock(root, repo) is Some(writer) else {
        ignore(
          @queries.retry_ref_garbage(
            pool,
            row.id,
            "repository busy",
            delay_seconds=1L,
          ),
        )
        continue
      }
      defer writer.close()
      // Recheck repository ownership under the write lock.
      guard @repo_db.find_git_owner(
          pool,
          row.repository_id,
          row.owner,
          row.name,
        )
        is Some(_) else {
        ignore(@queries.delete_ref_garbage(pool, row.id))
        continue
      }
      // Recheck whether a concurrent rerun, active checkout, or merge check
      // reactivated protection for this ref before deleting it.
      if @queries.ref_garbage_protected(
          pool,
          row.repository_id,
          row.kind,
          row.ref_name,
          row.run_id,
        ) {
        ignore(@queries.delete_ref_garbage(pool, row.id))
        continue
      }
      let git_dir = @repository.resolve_repository_dir(root, repo)
      match resolve_ref_oid(git_dir, row.ref_name) {
        None =>
          // Already deleted by an earlier attempt.
          ignore(@queries.delete_ref_garbage(pool, row.id))
        Some(current_oid) if current_oid != row.expected_oid =>
          // A replacement ref now points to a different OID; never delete it.
          ignore(@queries.delete_ref_garbage(pool, row.id))
        Some(_) => {
          delete_ref(git_dir, row.ref_name, row.expected_oid)
          ignore(@queries.delete_ref_garbage(pool, row.id))
          deleted += 1
        }
      }
    } catch {
      err if @async.is_being_cancelled() => raise err
      err => {
        let message = match err {
          @domain.BadRequest(message~) | @gitops.Failure(message~) => message
          _ => "\{err}"
        }
        ignore(
          @queries.retry_ref_garbage(
            pool,
            row.id,
            message,
            delay_seconds=retry_delay_seconds,
          ),
        )
      }
    }
  }
  deleted
}

///|
/// Apply repository retention controls: expire eligible completed attempt logs
/// separately from run results, journal eligible Git ref deletions in
/// `repository_ref_garbage`, and execute due deletions under the repository lock.
pub async fn apply_repository_retention(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  policy : RetentionPolicy,
  now_utc? : String,
  archive_limit~ : Int64 = repository_source_archive_limit,
  delete_ref~ : async (String, String, String) -> Unit = default_compare_and_delete_ref,
  execute_journal~ : Bool = true,
) -> RetentionCleanupResult {
  let git_dir = @repository.resolve_repository_dir(root, scope.repo)
  let preview = inspect_repository_retention(
    pool,
    scope,
    git_dir,
    policy,
    now_utc?,
    archive_limit~,
  )
  let log_cutoff : String? = match policy.log_retention_days {
    Some(days) => Some(@queries.utc_cutoff_before_days(pool, days, now_utc?))
    None => None
  }
  let (expired_log_attempts, reclaimed_log_bytes, journaled_refs) = pool.with_transaction(tx => {
      let (exp_attempts, exp_bytes) = match log_cutoff {
        Some(cutoff) =>
          @queries.expire_completed_run_logs_tx(tx, scope.id, cutoff)
        None => (0L, 0L)
      }
      let mut journaled = 0L
      for item in preview.reclaimable_refs {
        @queries.enqueue_ref_garbage_tx(
          tx,
          scope.id,
          item.ref_name,
          item.oid,
          item.kind,
          item.run_id,
        )
        journaled += 1L
      }
      (exp_attempts, exp_bytes, journaled)
    },
  )
  let deleted_refs = if execute_journal {
    process_repository_ref_garbage(
      pool,
      root,
      repository_id=scope.id,
      delete_ref~,
    )
  } else {
    0
  }
  let pending_journal_items = @queries.count_ref_garbage(pool, scope.id)
  {
    expired_log_attempts,
    reclaimed_log_bytes,
    journaled_refs,
    deleted_refs,
    pending_journal_items,
  }
}
