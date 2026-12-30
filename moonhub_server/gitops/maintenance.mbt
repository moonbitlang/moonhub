///|
async fn count_loose_refs_bounded(
  dir : String,
  remaining : Ref[Int32],
  depth : Int32,
) -> Bool {
  if depth > 16 || !@fs.exists(dir) {
    return depth <= 16
  }
  let kind = @fs.kind(dir, follow_symlink=false) catch { _ => return false }
  guard kind is Directory else { return false }
  let names = @fs.readdir(
    dir,
    include_hidden=false,
    include_special=false,
    sort=false,
  ) catch {
    _ => return false
  }
  for name in names {
    if name.has_suffix(".lock") {
      continue
    }
    let child = "\{dir}/\{name}"
    match (@fs.kind(child, follow_symlink=false) catch { _ => return false }) {
      Directory =>
        if !count_loose_refs_bounded(child, remaining, depth + 1) {
          return false
        }
      Regular => {
        remaining.val -= 1
        if remaining.val < 0 {
          return false
        }
      }
      _ => ()
    }
  }
  true
}

///|
pub async fn has_commit_graph(git_dir : String) -> Bool {
  @fs.exists("\{git_dir}/objects/info/commit-graph") ||
  @fs.exists("\{git_dir}/objects/info/commit-graphs/commit-graph-chain")
}

///|
pub async fn loose_refs_exceed(git_dir : String, threshold : Int32) -> Bool {
  if threshold <= 0 {
    return true
  }
  let remaining : Ref[Int32] = Ref(threshold)
  !count_loose_refs_bounded("\{git_dir}/refs/heads", remaining, 0) ||
  !count_loose_refs_bounded("\{git_dir}/refs/tags", remaining, 0)
}

///|
pub async fn needs_browse_maintenance(
  git_dir : String,
  pack_refs_threshold~ : Int32 = 128,
) -> Bool {
  if !@fs.exists("\{git_dir}/HEAD") || !@fs.exists("\{git_dir}/objects") {
    return false
  }
  (
    !has_commit_graph(git_dir) &&
    commit_at_ref(git_dir, "HEAD", object_mode=RawObjects) is Some(_)
  ) ||
  loose_refs_exceed(git_dir, pack_refs_threshold)
}

///|
async fn run_maintenance_git(
  git_dir : String,
  args : Array[String],
  timeout_ms : Int32,
) -> Unit {
  let command = [
    "--git-dir=\{git_dir}",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "gc.auto=0",
    ..args,
  ]
  ignore(
    @async.with_timeout_opt(timeout_ms, () => {
      @process.collect_output("git", command)
    }) catch {
      err if @async.is_being_cancelled() => raise err
      _ => None
    },
  )
}

///|
pub async fn maintain_browse_indexes(
  git_dir : String,
  pack_refs_threshold~ : Int32 = 128,
  force_commit_graph~ : Bool = false,
  timeout_ms~ : Int32 = 120000,
) -> Unit {
  if !@fs.exists("\{git_dir}/HEAD") || !@fs.exists("\{git_dir}/objects") {
    return
  }
  if (force_commit_graph || !has_commit_graph(git_dir)) &&
    commit_at_ref(git_dir, "HEAD", object_mode=RawObjects) is Some(_) {
    run_maintenance_git(
      git_dir,
      ["commit-graph", "write", "--reachable", "--changed-paths", "--split"],
      timeout_ms,
    )
  }
  if loose_refs_exceed(git_dir, pack_refs_threshold) {
    run_maintenance_git(git_dir, ["pack-refs", "--all"], timeout_ms)
  }
}
