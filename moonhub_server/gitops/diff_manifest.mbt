///|
fn compare_diff_files(a : DiffFile, b : DiffFile) -> Int32 {
  let ap = if a.new_path.is_empty() { a.old_path } else { a.new_path }
  let bp = if b.new_path.is_empty() { b.old_path } else { b.new_path }
  if ap.has_suffix(".mbti") != bp.has_suffix(".mbti") {
    if ap.has_suffix(".mbti") {
      -1
    } else {
      1
    }
  } else {
    let order = ap.lexical_compare(bp)
    if order == 0 {
      a.id.lexical_compare(b.id)
    } else {
      order
    }
  }
}

///|
// Bound uninterrupted CPU work even for large comparisons. Sorting a whole
// manifest synchronously would prevent the deadline/cancellation from firing.
async fn sort_diff_files(files : Array[DiffFile]) -> Array[DiffFile] {
  let mut chunks : Array[Array[DiffFile]] = []
  for start = 0; start < files.length(); start = start + 256 {
    let end = if start + 256 < files.length() {
      start + 256
    } else {
      files.length()
    }
    let chunk = files[start:end].to_owned()
    chunk.sort_by(compare_diff_files)
    chunks.push(chunk)
    @async.sleep(0)
  }
  while chunks.length() > 1 {
    let merged = []
    for c = 0; c < chunks.length(); c = c + 2 {
      if c + 1 == chunks.length() {
        merged.push(chunks[c])
        continue
      }
      let a = chunks[c]
      let b = chunks[c + 1]
      let out = []
      for i = 0, j = 0; i < a.length() || j < b.length(); {
        if out.length() % 256 == 0 {
          @async.sleep(0)
        }
        if j == b.length() ||
          (i < a.length() && compare_diff_files(a[i], b[j]) <= 0) {
          out.push(a[i])
          continue i + 1, j
        } else {
          out.push(b[j])
          continue i, j + 1
        }
      }
      merged.push(out)
    }
    chunks = merged
  }
  chunks.get(0).unwrap_or([])
}

///|
priv struct FullManifest {
  files : Array[DiffFile]
  summary : DiffSummary
}

///|
async fn parse_diff_files(
  raw : Bytes,
  stats~ : Map[String, (Int32?, Int32?, String)] = Map([]),
) -> FullManifest {
  let fields : Array[BytesView] = []
  let mut start = 0
  for i in 0..<raw.length() {
    if i % 65536 == 0 {
      @async.sleep(0)
    }
    if raw[i] == 0 {
      fields.push(raw[start:i])
      start = i + 1
    }
  }
  guard start == raw.length() else {
    raise DiffFailure("invalid Git file manifest")
  }
  let files : Array[DiffFile] = []
  let mut additions = 0L
  let mut deletions = 0L
  let mut binary_files = 0
  let mut complete = true
  let mut i = 0
  while i < fields.length() {
    if files.length() % 256 == 0 {
      @async.sleep(0)
    }
    let meta = diff_text(fields[i]).split(" ").map(s => s.to_owned()).collect()
    guard meta.length() == 5 &&
      meta[0].has_prefix(":") &&
      i + 1 < fields.length() else {
      raise DiffFailure("invalid Git file manifest")
    }
    let status = meta[4]
    let old_bytes = fields[i + 1]
    let mut new_bytes = old_bytes
    i += 2
    if status.has_prefix("R") || status.has_prefix("C") {
      guard i < fields.length() else {
        raise DiffFailure("invalid Git rename record")
      }
      new_bytes = fields[i]
      i += 1
    }
    let stat_key = @crypto.bytes_to_hex_string(old_bytes.to_owned()) +
      ":" +
      @crypto.bytes_to_hex_string(new_bytes.to_owned())
    let stat = stats.get(stat_key).unwrap_or((None, None, "unavailable"))
    match stat {
      (Some(added), Some(removed), "text") => {
        additions += added.to_int64()
        deletions += removed.to_int64()
      }
      (_, _, "binary") => binary_files += 1
      _ => complete = false
    }
    let old_bytes = if status == "A" { b""[:] } else { old_bytes }
    let new_bytes = if status == "D" { b""[:] } else { new_bytes }
    let (old_path, old_error) = display_git_path(old_bytes)
    let (new_path, new_error) = display_git_path(new_bytes)
    let path_error = if old_error || new_error {
      Some(
        "non-UTF-8 path; structured diff and inline comments are unavailable for this file",
      )
    } else {
      None
    }
    let old_mode = meta[0][1:].to_owned()
    let new_mode = meta[1]
    guard [meta[2], meta[3]].all(id => valid_commit_sha(id)) else {
      raise DiffFailure("invalid Git object identity")
    }
    let id = if path_error is Some(_) {
      diff_identity([
        "raw-path-bytes",
        @crypto.bytes_to_hex_string(old_bytes.to_owned()),
        @crypto.bytes_to_hex_string(new_bytes.to_owned()),
        old_mode,
        new_mode,
        meta[2],
        meta[3],
      ])
    } else {
      diff_identity([old_path, new_path, old_mode, new_mode, meta[2], meta[3]])
    }
    files.push({
      id,
      status,
      old_path,
      new_path,
      old_mode,
      new_mode,
      old_blob: meta[2],
      new_blob: meta[3],
      path_error,
      additions: stat.0,
      deletions: stat.1,
      stats_status: Some(stat.2),
    })
  }
  {
    files: sort_diff_files(files),
    summary: {
      total_files: files.length(),
      additions: if complete {
        Some(additions)
      } else {
        None
      },
      deletions: if complete {
        Some(deletions)
      } else {
        None
      },
      binary_files,
    },
  }
}

///|
fn diff_comparison_id(
  git_dir : String,
  base_sha : String,
  head_sha : String,
  object_mode : GitObjectMode,
) -> String {
  match object_mode {
    RespectReplacements => diff_identity([git_dir, base_sha, head_sha])
    RawObjects => diff_identity([git_dir, base_sha, head_sha, "raw-objects"])
  }
}

///|
async fn DiffExecutor::full_manifest(
  self : DiffExecutor,
  git_dir : String,
  base_sha : String,
  head_sha : String,
  object_mode : GitObjectMode,
) -> FullManifest {
  guard valid_commit_sha(base_sha) && valid_commit_sha(head_sha) else {
    raise @domain.BadRequest(message="fixed comparison SHAs are required")
  }
  let key = manifest_cache_key(git_dir, base_sha, head_sha, object_mode)
  let value = self.compute_cached(key, "manifest", () => {
    let started = @async.now()
    let raw = bounded_process(
      "git",
      git_args(
        git_dir,
        [
          "diff", "--raw", "-z", "--no-abbrev", "--no-ext-diff", "--no-textconv",
          "--find-renames", base_sha, head_sha, "--",
        ],
        object_mode~,
      ),
      "",
      16777216,
    )
    self.output_bytes += raw.length().to_int64()
    // Both reads share the manifest execution permit and deadline. A numstat
    // failure leaves navigable metadata with explicit unavailable statistics.
    // Reserve the final quarter for parsing, sorting and cache accounting.
    let stats_budget = self.deadline_ms -
      (@async.now() - started).to_int() -
      (self.deadline_ms / 4).max(1)
    let stats = if stats_budget <= 0 {
      Map([])
    } else {
      @async.with_timeout(
        stats_budget.min(2000),
        () => {
          let output = bounded_process(
            "git",
            git_args(
              git_dir,
              [
                "diff", "--numstat", "-z", "--no-ext-diff", "--no-textconv", "--find-renames",
                base_sha, head_sha, "--",
              ],
              object_mode~,
            ),
            "",
            16777216,
          )
          self.output_bytes += output.length().to_int64()
          parse_diff_numstat(output)
        },
        error=DiffFailure("statistics unavailable"),
      ) catch {
        DiffFailure(_) | Failure(_) => Map([])
        err => raise err
      }
    }
    Manifest(parse_diff_files(raw, stats~))
  })
  guard value is Manifest(full) else {
    raise DiffFailure("invalid diff cache entry")
  }
  full
}

///|
pub async fn DiffExecutor::changed_file_count(
  self : DiffExecutor,
  git_dir : String,
  base_sha : String,
  head_sha : String,
) -> Int32 {
  self.full_manifest(git_dir, base_sha, head_sha, RespectReplacements).summary.total_files
}

///|
fn manifest_page(
  git_dir : String,
  base_sha : String,
  head_sha : String,
  full : FullManifest,
  page : Int32,
  object_mode : GitObjectMode,
) -> DiffManifest {
  let files = full.files
  let start = (page - 1) * 100
  {
    protocol: @diff_protocol.protocol_version,
    engine: @diff_protocol.engine_version,
    comparison_id: diff_comparison_id(git_dir, base_sha, head_sha, object_mode),
    base_sha,
    head_sha,
    page,
    has_more: files.length() > start + 100,
    total_files: Some(full.summary.total_files),
    summary: Some(full.summary),
    files: if start >= files.length() {
      []
    } else {
      let end = if start + 100 < files.length() {
        start + 100
      } else {
        files.length()
      }
      files[start:end].to_owned()
    },
  }
}

///|
pub async fn DiffExecutor::manifest(
  self : DiffExecutor,
  git_dir : String,
  base_sha : String,
  head_sha : String,
  page~ : Int32 = 1,
  object_mode~ : GitObjectMode = RespectReplacements,
) -> DiffManifest {
  guard page > 0 && page <= 100000 else {
    raise @domain.BadRequest(message="a positive diff page is required")
  }
  let full = self.full_manifest(git_dir, base_sha, head_sha, object_mode)
  manifest_page(git_dir, base_sha, head_sha, full, page, object_mode)
}

///|
// The caller supplies an already authorized, stored anchor. No caller-supplied
// path is interpreted as a Git object or used to read a source file.
pub async fn DiffExecutor::locate_anchor(
  self : DiffExecutor,
  git_dir : String,
  anchor : DiffAnchor,
) -> (DiffManifest, String)? {
  let path = if anchor.side == "old" {
    anchor.old_path
  } else {
    anchor.new_path
  }
  guard !path.is_empty() && (anchor.side == "old" || anchor.side == "new") else {
    return None
  }
  let full = self.full_manifest(
    git_dir,
    anchor.base_sha,
    anchor.head_sha,
    RespectReplacements,
  )
  for i, file in full.files {
    if i % 256 == 0 {
      @async.sleep(0)
    }
    if file.path_error is None &&
      file.old_path == anchor.old_path &&
      file.new_path == anchor.new_path {
      return Some(
        (
          manifest_page(
            git_dir,
            anchor.base_sha,
            anchor.head_sha,
            full,
            i / 100 + 1,
            RespectReplacements,
          ),
          file.id,
        ),
      )
    }
  }
  None
}

///|
// Only the two counts are text. Paths stay byte-exact through NUL parsing,
// including rename records whose first path is empty after the second tab.
async fn parse_diff_numstat(
  raw : Bytes,
) -> Map[String, (Int32?, Int32?, String)] {
  let fields : Array[BytesView] = []
  let mut start = 0
  for i in 0..<raw.length() {
    if i % 65536 == 0 {
      @async.sleep(0)
    }
    if raw[i] == 0 {
      fields.push(raw[start:i])
      start = i + 1
    }
  }
  guard start == raw.length() else {
    raise DiffFailure("invalid Git statistics")
  }
  let stats = Map([])
  let mut i = 0
  while i < fields.length() {
    if i % 256 == 0 {
      @async.sleep(0)
    }
    let record = fields[i]
    let tabs : Array[Int32] = []
    for j in 0..<record.length() {
      if record[j] == 9 {
        tabs.push(j)
      }
      if tabs.length() == 2 {
        break
      }
    }
    guard tabs.length() == 2 else {
      raise DiffFailure("invalid Git statistics")
    }
    let added = diff_text(record[:tabs[0]])
    let removed = diff_text(record[tabs[0] + 1:tabs[1]])
    let mut old_path = record[tabs[1] + 1:]
    let mut new_path = old_path
    i += 1
    if old_path.length() == 0 {
      guard i + 1 < fields.length() else {
        raise DiffFailure("invalid Git rename statistics")
      }
      old_path = fields[i]
      new_path = fields[i + 1]
      i += 2
    }
    let key = @crypto.bytes_to_hex_string(old_path.to_owned()) +
      ":" +
      @crypto.bytes_to_hex_string(new_path.to_owned())
    stats[key] = if added == "-" || removed == "-" {
      (None, None, "binary")
    } else {
      let a = @string.parse_int(added) catch {
        _ => raise DiffFailure("invalid Git statistics")
      }
      let d = @string.parse_int(removed) catch {
        _ => raise DiffFailure("invalid Git statistics")
      }
      guard a >= 0 && d >= 0 else {
        raise DiffFailure("invalid Git statistics")
      }
      (Some(a), Some(d), "text")
    }
  }
  stats
}

///|
fn manifest_cache_key(
  git_dir : String,
  base_sha : String,
  head_sha : String,
  object_mode : GitObjectMode,
) -> String {
  "manifest:" +
  diff_identity([
    @diff_protocol.protocol_version,
    diff_comparison_id(git_dir, base_sha, head_sha, object_mode),
  ])
}

///|
// Only incomplete statistics can be invalidated by a read-side retry. Complete
// immutable manifests retain their normal shared cache and coalescing policy.
pub fn DiffExecutor::retry_unavailable_statistics(
  self : DiffExecutor,
  git_dir : String,
  base_sha : String,
  head_sha : String,
  object_mode~ : GitObjectMode = RespectReplacements,
) -> Bool {
  let key = manifest_cache_key(git_dir, base_sha, head_sha, object_mode)
  guard self.cache.get(key) is Some((Manifest(full), size)) &&
    full.summary.additions is None else {
    return false
  }
  self.cache.remove(key)
  self.cache_bytes -= size
  self.cache_evictions += 1
  self.shrink_cache()
  true
}
