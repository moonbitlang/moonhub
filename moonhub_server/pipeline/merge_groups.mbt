///|
priv enum MergeGroupStep {
  Idle
  Processed
  Busy
}

///|
async fn publish_matched_workflow_run(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  dir : String,
  actor_name : String,
  run_trigger : @runtime.RunTrigger,
  branch : String,
  sha : String,
  path : String,
  source : String,
  run_pin : String,
  already_recorded : async () -> Bool,
) -> Bool {
  let context = run_trigger.context(scope.repo.path(), sha)
  let definition = @workflow.resolve_context(
    read_workflow_definition(dir, sha, source),
    context,
  )
  let freeze = @runtime.source_archive_needs_freeze(dir, sha, definition)
  guard @repository.try_repository_write_lock(root, scope.repo) is Some(lock) else {
    return true
  }
  defer lock.close()
  @repository.require_current_scope(pool, scope)
  let actor = @identity.active_user_by_name(pool, actor_name)
  ignore(@runtime.require_run_author(pool, actor, scope.repo))
  if already_recorded() {
    return false
  }
  ignore(@gitops.merge_git(dir, ["update-ref", "--no-deref", run_pin, sha]))
  @runtime.with_source_archive(
    pool,
    dir,
    run_pin,
    sha,
    definition,
    () => {
      @repository.require_current_scope(pool, scope)
      ignore(@runtime.require_run_author(pool, actor, scope.repo))
      pool.with_transaction(tx => {
        ignore(
          insert_run_snapshot(
            tx,
            Initial(run_trigger, {
              repository_id: scope.id,
              actor_id: actor.id,
              workflow_path: path,
              workflow_name: if definition.name.is_empty() {
                path
              } else {
                definition.name
              },
              branch,
              sha,
              pin: run_pin,
              source,
              definition,
              repository: context.repository,
            }),
          ),
        )
      })
      ((), true)
    },
    freeze~,
  )
  false
}

///|
async fn publish_merge_group_workflows(
  pool : @database.Database,
  root : String,
  scope : @repository.RepositoryScope,
  dir : String,
  row : @queries.GroupCandidate,
  event : @runtime.MergeGroupEvent,
) -> (String, Bool) {
  let id : Int64 = row.id
  let sha : String = row.head_sha
  let branch = row.head_ref
    .strip_prefix("refs/heads/")
    .unwrap_or(row.head_ref)
    .to_owned()
  let run_trigger : @runtime.RunTrigger = MergeGroup(
    @runtime.MergeGroupId::new(id),
    event,
  )
  let listing = list_workflow_entries(dir, sha)
  guard listing.entries.length() <= 64 else {
    raise @domain.BadRequest(
      message="Merge group contains more than 64 workflow files.",
    )
  }
  let sources = read_workflow_batch(dir, listing.entries)
  let mut diagnostic = ""
  for entry in listing.entries {
    let path = entry.path
    if @queries.group_run(pool, id, path) is Some(_) {
      continue
    }
    try {
      @runtime.validate_workflow_path(path)
      let source = require_batched_workflow_source(sources, path)
      guard @workflow.triggers(source).matches_merge_group(row.target_branch) else {
        continue
      }
      if publish_matched_workflow_run(
          pool,
          root,
          scope,
          dir,
          row.actor,
          run_trigger,
          branch,
          sha,
          path,
          source,
          "refs/moonhub/pipelines/merge-group/\{id}/" +
          @identity.hash_token(path),
          () => @queries.group_run(pool, id, path) is Some(_),
        ) {
        return ("", true)
      }
    } catch {
      @workflow.InvalidWorkflow(message)
      | @domain.BadRequest(message~)
      | @gitops.Failure(message~) =>
        if diagnostic.is_empty() {
          diagnostic = path + ": " + message
        }
      err => raise err
    }
  }
  (diagnostic, false)
}

///|
async fn cancel_obsolete_merge_groups(pool : @database.Database) -> Bool {
  let rows = @queries.obsolete_group_runs(pool)
  if rows.is_empty() {
    return false
  }
  pool.with_transaction(tx => {
    for row in rows {
      @runtime.cancel_run_in_transaction(tx, row.id)
    }
  })
  true
}

///|
pub async fn run_next_merge_group_workflow(
  pool : @database.Database,
  root : String,
) -> Bool {
  run_next_merge_group_workflow_step(pool, root) is Processed
}

///|
async fn run_next_merge_group_workflow_step(
  pool : @database.Database,
  root : String,
) -> MergeGroupStep {
  let cancelled = cancel_obsolete_merge_groups(pool)
  let row = @queries.next_group(pool)
  let busy_or_done = if cancelled { Processed } else { Busy }
  guard row is Some(row) else {
    return if cancelled { Processed } else { Idle }
  }
  let id : Int64 = row.id
  let repo : @domain.RepoId = { owner: row.owner, name: row.repository_name, }
  errdefer @async.protect_from_cancel(() => {
    ignore(@queries.defer_group(pool, id)) catch {
      _ => ()
    }
  })
  let mut should_wake_merge_worker = false
  try {
    let actor = @identity.active_user_by_name(pool, row.actor)
    let scope = @runtime.require_run_author(pool, actor, repo)
    guard @repository.try_repository_reader_lock(root, scope.id)
      is Some(lifetime) else {
      return busy_or_done
    }
    defer lifetime.close()
    // Create the merge-group head ref under a brief write lock, then scan workflows lock-free.
    let (dir, group) = {
      guard @repository.try_repository_write_lock(root, scope.repo)
        is Some(lock) else {
        return busy_or_done
      }
      defer lock.close()
      ignore(@runtime.require_run_author(pool, actor, repo))
      @repository.require_current_scope(pool, scope)
      let dir = @repository.resolve_repository_dir(root, scope.repo)
      guard @queries.group_current(pool, id, scope.id) is Some(_) else {
        return Processed
      }
      let head_ref : String = row.head_ref
      let head_sha : String = row.head_sha
      let (exists, value) = @gitops.merge_git_command(dir, [
        "rev-parse", "--verify", "--quiet", head_ref,
      ])
      if exists != 0 {
        ignore(
          @gitops.merge_git(
            dir,
            ["update-ref", "--no-deref", "--stdin"],
            input="create \{head_ref} \{head_sha}\n",
          ),
        )
      } else {
        guard value.trim() == head_sha else {
          raise @domain.BadRequest(message="Merge group ref is already in use.")
        }
      }
      let group : @runtime.MergeGroupEvent = {
        action: "checks_requested",
        reference: head_ref,
        merge_group: {
          head_sha,
          head_ref,
          base_sha: row.base_sha,
          base_ref: "refs/heads/" + row.target_branch,
        },
        repository: { full_name: repo.path(), id: scope.id.to_string(), },
        sender: {
          login: actor.name_key,
          username: actor.name_key,
          id: actor.id.to_string(),
        },
        schema_version: None,
        event: None,
        occurred_at: None,
      }
      ignore(
        @webhook_db.publish_group_event(
          pool,
          scope.id,
          "merge-group:" + id.to_string(),
          {
            ..group,
            schema_version: Some(1),
            event: Some("merge_group"),
            occurred_at: Some(@webhook_db.group_timestamp(pool)),
          },
        ),
      )
      (dir, group)
    }
    let (diagnostic, busy) = publish_merge_group_workflows(
      pool, root, scope, dir, row, group,
    ) catch {
      @domain.BadRequest(message~) => (message, false)
      err => raise err
    }
    if busy {
      return busy_or_done
    }
    pool.with_transaction(tx => {
      ignore(@queries.mark_group_started(tx, diagnostic, id))
      ignore(@queries.wake_queue_entry(tx, (row.entry_id : Int64)))
    })
    should_wake_merge_worker = true
  } catch {
    @domain.Forbidden(_) | @domain.Unauthorized(_) | @domain.NotFound(_) =>
      ignore(@queries.defer_group(pool, id))
    @domain.BadRequest(message~) => {
      pool.with_transaction(tx => {
        ignore(@queries.fail_group(tx, message, id))
        ignore(@queries.wake_queue_entry(tx, (row.entry_id : Int64)))
      })
      should_wake_merge_worker = true
    }
    err => raise err
  }
  if should_wake_merge_worker {
    @collaboration.wake_merge_worker()
  }
  Processed
}
