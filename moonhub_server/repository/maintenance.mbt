///|
pub async fn maintain_repository_indexes(
  root : String,
  repo : @domain.RepoId,
  pack_refs_threshold~ : Int32 = 128,
  force_commit_graph~ : Bool = false,
) -> Bool {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  guard try_repository_write_lock(root, repo) is Some(lock) else {
    return false
  }
  defer lock.close()
  let git_dir = resolve_repository_dir(root, repo) catch { _ => return false }
  if !force_commit_graph &&
    !@gitops.needs_browse_maintenance(git_dir, pack_refs_threshold~) {
    return false
  }
  @gitops.maintain_browse_indexes(
    git_dir,
    pack_refs_threshold~,
    force_commit_graph~,
  )
  true
}

///|
pub async fn run_repository_maintenance_pass(
  pool : @database.Database,
  root : String,
  pack_refs_threshold~ : Int32 = 128,
) -> Int32 {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let work = "\{root}/.repository-maintenance"
  @fs.mkdir(work, recursive=true, permission=0o700) catch {
    err => if !@fs.exists(work) { raise err }
  }
  guard @fs.realpath(work) == work else { return 0 }
  guard @gitops.try_file_lock("\{work}/worker.lock") is Some(lock) else {
    return 0
  }
  defer lock.close()
  let repos = @repo_db.ready_names(pool)
  let mut maintained = 0
  for row in repos {
    let repo : @domain.RepoId = { owner: row.owner, name: row.name, }
    let done = maintain_repository_indexes(
      root,
      repo,
      pack_refs_threshold~,
      force_commit_graph=false,
    ) catch {
      err if @async.is_being_cancelled() => raise err
      err => {
        println("repository maintenance failed for \{repo.path()}: \{err}")
        false
      }
    }
    if done {
      maintained += 1
    }
  }
  maintained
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
    for ;; {
      @async.sleep(10000)
      ignore(
        run_repository_maintenance_pass(pool, root) catch {
          err if @async.is_being_cancelled() => raise err
          err => {
            println("repository maintenance worker failed: \{err}")
            0
          }
        },
      )
      @async.sleep(50000)
    }
  })
}
