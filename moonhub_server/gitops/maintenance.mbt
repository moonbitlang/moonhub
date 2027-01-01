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
fn is_hex_fanout_dir(name : String) -> Bool {
  if name.length() != 2 {
    return false
  }
  for ch in name {
    let hex = (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')
    if !hex {
      return false
    }
  }
  true
}

///|
pub async fn loose_refs_exceed(git_dir : String, threshold : Int32) -> Bool {
  if threshold <= 0 {
    return true
  }
  let remaining : Ref[Int32] = Ref(threshold)
  !count_loose_refs_bounded("\{git_dir}/refs", remaining, 0)
}

///|
async fn needs_pack_refs(git_dir : String, threshold : Int32) -> Bool {
  if threshold <= 0 {
    return true
  }
  // Keep refs/heads and refs/tags tightly packed so browse ref fingerprinting
  // only touches a small bounded number of loose files per request, while also
  // packing refs/moonhub/* and refs/pull/* once total loose refs grow.
  let browse_remaining : Ref[Int32] = Ref(threshold.min(32))
  if !count_loose_refs_bounded("\{git_dir}/refs/heads", browse_remaining, 0) ||
    !count_loose_refs_bounded("\{git_dir}/refs/tags", browse_remaining, 0) {
    return true
  }
  loose_refs_exceed(git_dir, threshold)
}

///|
pub async fn loose_objects_exceed(git_dir : String, threshold : Int32) -> Bool {
  if threshold <= 0 {
    return true
  }
  let objects_dir = "\{git_dir}/objects"
  if !@fs.exists(objects_dir) {
    return false
  }
  let dirs = @fs.readdir(
    objects_dir,
    include_hidden=false,
    include_special=false,
    sort=false,
  ) catch {
    _ => return false
  }
  let mut remaining = threshold
  for name in dirs {
    if !is_hex_fanout_dir(name) {
      continue
    }
    let shard = "\{objects_dir}/\{name}"
    let files = @fs.readdir(
      shard,
      include_hidden=false,
      include_special=false,
      sort=false,
    ) catch {
      _ => continue
    }
    for file in files {
      if file.has_prefix("tmp_") {
        continue
      }
      remaining -= 1
      if remaining < 0 {
        return true
      }
    }
  }
  false
}

///|
pub async fn needs_browse_maintenance(
  git_dir : String,
  pack_refs_threshold~ : Int32 = 128,
  loose_objects_threshold~ : Int32 = 512,
) -> Bool {
  if !@fs.exists("\{git_dir}/HEAD") || !@fs.exists("\{git_dir}/objects") {
    return false
  }
  (
    !has_commit_graph(git_dir) &&
    commit_at_ref(git_dir, "HEAD", object_mode=RawObjects) is Some(_)
  ) ||
  needs_pack_refs(git_dir, pack_refs_threshold) ||
  loose_objects_exceed(git_dir, loose_objects_threshold)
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
/// Pack loose refs into `packed-refs`. Fast (typically a few milliseconds) and
/// should run under the repository write lock so concurrent ref updates stay
/// serialized.
pub async fn pack_repository_refs(
  git_dir : String,
  pack_refs_threshold~ : Int32 = 128,
  timeout_ms~ : Int32 = 120000,
) -> Bool {
  if !@fs.exists("\{git_dir}/HEAD") || !@fs.exists("\{git_dir}/objects") {
    return false
  }
  if needs_pack_refs(git_dir, pack_refs_threshold) {
    run_maintenance_git(git_dir, ["pack-refs", "--all"], timeout_ms)
    return true
  }
  false
}

///|
/// Geometrically repack loose objects (without pruning unreachable objects)
/// and refresh split commit-graph files. Safe to run concurrently with active
/// Git pushes and readers while holding only a shared reader lock against
/// physical deletion/transfer, so large repositories never stall pushes behind
/// multi-second maintenance work.
pub async fn maintain_repository_objects(
  git_dir : String,
  loose_objects_threshold~ : Int32 = 512,
  force_commit_graph~ : Bool = false,
  timeout_ms~ : Int32 = 120000,
) -> Bool {
  if !@fs.exists("\{git_dir}/HEAD") || !@fs.exists("\{git_dir}/objects") {
    return false
  }
  let mut changed = false
  let repacked = loose_objects_exceed(git_dir, loose_objects_threshold)
  if repacked {
    run_maintenance_git(
      git_dir,
      ["repack", "--geometric=2", "-d", "-l", "-q"],
      timeout_ms,
    )
    changed = true
  }
  if (force_commit_graph || repacked || !has_commit_graph(git_dir)) &&
    commit_at_ref(git_dir, "HEAD", object_mode=RawObjects) is Some(_) {
    run_maintenance_git(
      git_dir,
      ["commit-graph", "write", "--reachable", "--changed-paths", "--split"],
      timeout_ms,
    )
    changed = true
  }
  changed
}

///|
pub async fn maintain_browse_indexes(
  git_dir : String,
  pack_refs_threshold~ : Int32 = 128,
  loose_objects_threshold~ : Int32 = 512,
  force_commit_graph~ : Bool = false,
  timeout_ms~ : Int32 = 120000,
) -> Unit {
  ignore(pack_repository_refs(git_dir, pack_refs_threshold~, timeout_ms~))
  ignore(
    maintain_repository_objects(
      git_dir,
      loose_objects_threshold~,
      force_commit_graph~,
      timeout_ms~,
    ),
  )
}
