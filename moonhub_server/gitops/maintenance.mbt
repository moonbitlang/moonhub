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
fn is_hex_object_tail(name : String) -> Bool {
  let len = name.length()
  if len != 38 && len != 62 {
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
async fn collect_loose_object_shas(
  git_dir : String,
  limit : Int32,
) -> Array[String] {
  let shas : Array[String] = []
  let objects_dir = "\{git_dir}/objects"
  if limit <= 0 || !@fs.exists(objects_dir) {
    return shas
  }
  let dirs = @fs.readdir(
    objects_dir,
    include_hidden=false,
    include_special=false,
    sort=false,
  ) catch {
    _ => return shas
  }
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
      if !is_hex_object_tail(file) {
        continue
      }
      shas.push("\{name}\{file}")
      if shas.length() >= limit {
        return shas
      }
    }
  }
  shas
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
) -> Bool {
  let command = [
    "--git-dir=\{git_dir}",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "gc.auto=0",
    ..args,
  ]
  match
    (@async.with_timeout_opt(timeout_ms, () => {
      @process.collect_output("git", command)
    }) catch {
      err if @async.is_being_cancelled() => raise err
      _ => None
    }) {
    Some((code, _, _)) => code == 0
    None => false
  }
}

///|
async fn run_maintenance_git_with_input(
  git_dir : String,
  args : Array[String],
  input : String,
  timeout_ms : Int32,
) -> Bool {
  let command = [
    "--git-dir=\{git_dir}",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "gc.auto=0",
    ..args,
  ]
  match
    (@async.with_timeout_opt(timeout_ms, () => {
      @async.with_task_group(group => {
        let (stdin, writer) = @process.write_to_process()
        defer writer.close()
        let process = @process.spawn(
          group,
          "git",
          command,
          stdin~,
          stdout=@process.redirect_to_file("/dev/null"),
          stderr=@process.redirect_to_file("/dev/null"),
          cancel_handler=@process.graceful_cancel(timeout=5000),
        )
        group.spawn_bg(() => {
          writer.write(input)
          writer.close()
        })
        process.wait()
      })
    }) catch {
      err if @async.is_being_cancelled() => raise err
      _ => None
    }) {
    Some(code) => code == 0
    None => false
  }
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
    return run_maintenance_git(git_dir, ["pack-refs", "--all"], timeout_ms)
  }
  false
}

///|
/// Delete loose objects that are already stored in packfiles and remove empty
/// `objects/XX` fanout directories. MUST run under the exclusive repository
/// write lock so `rmdir` of fanout directories cannot race with concurrent
/// `git-receive-pack` quarantine migration or loose object creation.
pub async fn prune_packed_objects(
  git_dir : String,
  timeout_ms~ : Int32 = 120000,
) -> Bool {
  if !@fs.exists("\{git_dir}/HEAD") || !@fs.exists("\{git_dir}/objects") {
    return false
  }
  if !loose_objects_exceed(git_dir, 0) {
    return false
  }
  run_maintenance_git(git_dir, ["prune-packed", "-q"], timeout_ms)
}

///|
/// Pack loose objects append-only (preserving unreferenced objects),
/// consolidate small packfiles via multi-pack-index without touching
/// `objects/XX` fanout directories, and refresh split commit-graph files.
/// Safe to run concurrently with active Git pushes and readers while holding
/// only a shared reader lock against physical deletion/transfer.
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
  let mut packed = false
  if loose_objects_exceed(git_dir, loose_objects_threshold) {
    let shas = collect_loose_object_shas(git_dir, 50000)
    if !shas.is_empty() {
      let pack_dir = "\{git_dir}/objects/pack"
      @fs.mkdir(pack_dir, recursive=true, permission=0o755) catch {
        _ => ()
      }
      let buf = StringBuilder()
      for sha in shas {
        buf.write_string(sha)
        buf.write_char('\n')
      }
      if run_maintenance_git_with_input(
          git_dir,
          ["pack-objects", "--local", "--non-empty", "-q", "\{pack_dir}/pack"],
          buf.to_string(),
          timeout_ms,
        ) {
        packed = true
        changed = true
        ignore(
          run_maintenance_git(
            git_dir,
            ["multi-pack-index", "write"],
            timeout_ms,
          ),
        )
        ignore(
          run_maintenance_git(
            git_dir,
            ["multi-pack-index", "repack", "--batch-size=67108864"],
            timeout_ms,
          ),
        )
        ignore(
          run_maintenance_git(
            git_dir,
            ["multi-pack-index", "expire"],
            timeout_ms,
          ),
        )
      }
    }
  }
  if (force_commit_graph || packed || !has_commit_graph(git_dir)) &&
    commit_at_ref(git_dir, "HEAD", object_mode=RawObjects) is Some(_) {
    if run_maintenance_git(
        git_dir,
        ["commit-graph", "write", "--reachable", "--changed-paths", "--split"],
        timeout_ms,
      ) {
      changed = true
    }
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
  ignore(prune_packed_objects(git_dir, timeout_ms~))
}
