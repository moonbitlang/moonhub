///|
priv enum MaintenanceOutcome {
  Clean
  Maintained
  Busy
}

///|
async fn prepare_and_pack_refs(
  root : String,
  repo : @domain.RepoId,
  repository_id : @domain.RepositoryId?,
  pack_refs_threshold : Int32,
  force_commit_graph : Bool,
) -> (MaintenanceOutcome, String?, @filelock.FileLock?, Bool) {
  guard try_repository_write_lock(root, repo) is Some(write_lock) else {
    return (Busy, None, None, false)
  }
  defer write_lock.close()
  let reader_lock : @filelock.FileLock? = match repository_id {
    Some(id) =>
      match try_repository_reader_lock(root, id) {
        Some(lock) => Some(lock)
        None => return (Busy, None, None, false)
      }
    None => None
  }
  errdefer (if reader_lock is Some(lock) { lock.close() })
  let dir = resolve_repository_dir(root, repo) catch {
    _ => {
      if reader_lock is Some(lock) {
        lock.close()
      }
      return (Clean, None, None, false)
    }
  }
  if !force_commit_graph &&
    !@gitops.needs_browse_maintenance(dir, pack_refs_threshold~) {
    if reader_lock is Some(lock) {
      lock.close()
    }
    return (Clean, None, None, false)
  }
  // Only pack-refs and prune-packed mutate ref storage or rmdir loose fanout
  // directories and require the exclusive write lock. Returning releases
  // write_lock immediately so object packing, MIDX consolidation, and
  // commit-graph generation run under reader_lock without stalling pushes.
  let mut did_work = @gitops.pack_repository_refs(dir, pack_refs_threshold~)
  if @gitops.loose_objects_exceed(dir, 512) && @gitops.prune_packed_objects(dir) {
    did_work = true
  }
  (Maintained, Some(dir), reader_lock, did_work)
}

///|
async fn prune_packed_with_write_lock(
  root : String,
  repo : @domain.RepoId,
  dir : String,
) -> MaintenanceOutcome {
  guard try_repository_write_lock(root, repo) is Some(write_lock) else {
    return Busy
  }
  defer write_lock.close()
  ignore(@gitops.prune_packed_objects(dir))
  Maintained
}

///|
async fn maintain_repository_indexes_outcome(
  root : String,
  repo : @domain.RepoId,
  repository_id~ : @domain.RepositoryId? = None,
  pack_refs_threshold~ : Int32 = 128,
  force_commit_graph~ : Bool = false,
) -> MaintenanceOutcome {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let git_dir = resolve_repository_dir(root, repo) catch { _ => return Clean }
  if !force_commit_graph &&
    !@gitops.needs_browse_maintenance(git_dir, pack_refs_threshold~) {
    return Clean
  }
  let (outcome, resolved_dir, reader_lock, locked_work) = prepare_and_pack_refs(
    root, repo, repository_id, pack_refs_threshold, force_commit_graph,
  )
  defer (if reader_lock is Some(lock) { lock.close() })
  guard outcome is Maintained && resolved_dir is Some(dir) else {
    return outcome
  }
  let mut did_work = locked_work
  let had_excess_loose = @gitops.loose_objects_exceed(dir, 512)
  if @gitops.maintain_repository_objects(dir, force_commit_graph~) {
    did_work = true
  }
  if had_excess_loose {
    match prune_packed_with_write_lock(root, repo, dir) {
      Busy => return Busy
      Maintained => did_work = true
      Clean => ()
    }
  }
  if did_work {
    Maintained
  } else {
    Clean
  }
}

///|
pub async fn maintain_repository_indexes(
  root : String,
  repo : @domain.RepoId,
  pack_refs_threshold~ : Int32 = 128,
  force_commit_graph~ : Bool = false,
) -> Bool {
  maintain_repository_indexes_outcome(
    root,
    repo,
    pack_refs_threshold~,
    force_commit_graph~,
  )
  is Maintained
}

///|
async fn run_repository_maintenance_step(
  pool : @database.Database,
  root : String,
  pack_refs_threshold~ : Int32 = 128,
) -> (Int32, Int32) {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let work = "\{root}/.repository-maintenance"
  @fs.mkdir(work, recursive=true, permission=0o700) catch {
    err => if !@fs.exists(work) { raise err }
  }
  guard @fs.realpath(work) == work else { return (0, 0) }
  guard @gitops.try_file_lock("\{work}/worker.lock") is Some(lock) else {
    return (0, 0)
  }
  defer lock.close()
  let repos = @repo_db.ready_maintenance_targets(pool)
  let mut maintained = 0
  let mut busy = 0
  for row in repos {
    let repo : @domain.RepoId = { owner: row.owner, name: row.name, }
    let outcome = maintain_repository_indexes_outcome(
      root,
      repo,
      repository_id=Some(row.id),
      pack_refs_threshold~,
      force_commit_graph=false,
    ) catch {
      err if @async.is_being_cancelled() => raise err
      err => {
        println("repository maintenance failed for \{repo.path()}: \{err}")
        Clean
      }
    }
    match outcome {
      Maintained => maintained += 1
      Busy => busy += 1
      Clean => ()
    }
  }
  (maintained, busy)
}

///|
pub async fn run_repository_maintenance_pass(
  pool : @database.Database,
  root : String,
  pack_refs_threshold~ : Int32 = 128,
) -> Int32 {
  run_repository_maintenance_step(pool, root, pack_refs_threshold~).0
}

///|
pub fn start_repository_maintenance_worker(
  pool : @database.Database,
  root : String,
  group : @async.TaskGroup[Unit],
) -> Unit {
  if @config.env_value("MOONHUB_REPOSITORY_MAINTENANCE").unwrap_or("true") ==
    "false" {
    return
  }
  group.spawn_bg(no_wait=true, () => {
    @async.sleep(10000)
    for ;; {
      let (_, busy) = run_repository_maintenance_step(pool, root) catch {
        err if @async.is_being_cancelled() => raise err
        err => {
          println("repository maintenance worker failed: \{err}")
          (0, 0)
        }
      }
      // Retry promptly when an active repository was write-locked so steady
      // write traffic cannot starve ref packing and loose-object repacking.
      @async.sleep(if busy > 0 { 3000 } else { 30000 })
    }
  })
}
