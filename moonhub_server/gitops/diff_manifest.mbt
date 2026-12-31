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
      diff_identity(
        RawFile(
          @crypto.bytes_to_hex_string(old_bytes.to_owned()),
          @crypto.bytes_to_hex_string(new_bytes.to_owned()),
          old_mode,
          new_mode,
          meta[2],
          meta[3],
        ),
      )
    } else {
      diff_identity(
        File(old_path, new_path, old_mode, new_mode, meta[2], meta[3]),
      )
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
  diff_identity(Comparison(git_dir, base_sha, head_sha, object_mode))
}

///|

///|
/// Split combined `git diff --raw --numstat -z` output into its `--raw` prefix
/// and `--numstat` suffix without relying on path contents. Every raw record
/// begins with `:` and consumes 2 fields (or 3 for R/C), while numstat records
/// begin with a digit or `-`.
async fn split_raw_and_numstat(combined : Bytes) -> (Bytes, Bytes)? {
  let mut pos = 0
  let mut records = 0
  while pos < combined.length() && combined[pos] == b':' {
    if records % 256 == 0 {
      @async.sleep(0)
    }
    guard combined[pos:].find(b"\x00") is Some(hdr_len) else { return None }
    let header = diff_text(combined[pos:pos + hdr_len]) catch {
      _ => return None
    }
    let meta = header.split(" ").collect()
    guard meta.length() == 5 else { return None }
    let status = meta[4]
    pos += hdr_len + 1
    guard pos <= combined.length() && combined[pos:].find(b"\x00") is Some(p1) else {
      return None
    }
    pos += p1 + 1
    if status.has_prefix("R") || status.has_prefix("C") {
      guard pos <= combined.length() && combined[pos:].find(b"\x00") is Some(p2) else {
        return None
      }
      pos += p2 + 1
    }
    records += 1
  }
  Some((combined[:pos].to_owned(), combined[pos:].to_owned()))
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
    // Run `--raw --numstat -z` in one Git invocation so tree walk & rename
    // detection happen once instead of twice. Fall back to `--raw -z` alone if
    // combined statistics exceed the stats budget or output limit.
    let stats_budget = (self.deadline_ms - (self.deadline_ms / 4).max(1)).min(
      2000,
    )
    let combined : Bytes? = if stats_budget > 0 {
      @async.with_timeout(
        stats_budget,
        () => {
          let out = bounded_process(
            "git",
            git_args(
              git_dir,
              [
                "diff", "--raw", "--numstat", "-z", "--no-abbrev", "--no-ext-diff",
                "--no-textconv", "--find-renames", base_sha, head_sha, "--",
              ],
              object_mode~,
            ),
            "",
            16777216,
          )
          self.output_bytes += out.length().to_int64()
          Some(out)
        },
        error=DiffFailure("statistics unavailable"),
      ) catch {
        DiffFailure(_) | Failure(_) => None
        err => raise err
      }
    } else {
      None
    }
    match combined {
      Some(output) =>
        match split_raw_and_numstat(output) {
          Some((raw, numstat)) => {
            let stats = parse_diff_numstat(numstat) catch {
              DiffFailure(_) | Failure(_) => Map([])
              err => raise err
            }
            Manifest(parse_diff_files(raw, stats~))
          }
          None => {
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
            Manifest(parse_diff_files(raw))
          }
        }
      None => {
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
        Manifest(parse_diff_files(raw))
      }
    }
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
  object_mode~ : GitObjectMode = RespectReplacements,
) -> Int32 {
  self.full_manifest(git_dir, base_sha, head_sha, object_mode).summary.total_files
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
  let start = (page - 1) * @diff_protocol.FILES_PER_PAGE
  {
    protocol: @diff_protocol.protocol_version,
    engine: @diff_protocol.engine_version,
    comparison_id: diff_comparison_id(git_dir, base_sha, head_sha, object_mode),
    base_sha,
    head_sha,
    page,
    has_more: files.length() > start + @diff_protocol.FILES_PER_PAGE,
    total_files: Some(full.summary.total_files),
    summary: Some(full.summary),
    files: if start >= files.length() {
      []
    } else {
      let end = if start + @diff_protocol.FILES_PER_PAGE < files.length() {
        start + @diff_protocol.FILES_PER_PAGE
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
  object_mode~ : GitObjectMode = RespectReplacements,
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
    object_mode,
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
            i / @diff_protocol.FILES_PER_PAGE + 1,
            object_mode,
          ),
          file.id,
        ),
      )
    }
  }
  None
}

///|
async fn DiffExecutor::read_numstat(
  self : DiffExecutor,
  git_dir : String,
  base_sha : String,
  head_sha : String,
  object_mode : GitObjectMode,
) -> Bytes {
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
  output
}

///|
// Only the two counts are text. Paths stay byte-exact through NUL parsing,
// including rename records whose first path is empty after the second tab.
async fn read_numstat_records(
  raw : Bytes,
  consume : (BytesView, BytesView, (Int32, Int32)?) -> Unit,
) -> Unit {
  let mut start = 0
  fn field() -> BytesView raise {
    guard raw[start:].find(b"\x00") is Some(length) && length > 0 else {
      raise DiffFailure("invalid Git statistics")
    }
    let value = raw[start:start + length]
    start += length + 1
    value
  }
  let mut records = 0
  let mut batch_start = 0
  while start < raw.length() {
    if records % 256 == 0 || start - batch_start >= 65536 {
      @async.sleep(0)
      batch_start = start
    }
    let record = field()
    guard record.find(b"\t") is Some(first) &&
      record[first + 1:].find(b"\t") is Some(second) else {
      raise DiffFailure("invalid Git statistics")
    }
    let added = diff_text(record[:first])
    let removed = diff_text(record[first + 1:first + 1 + second])
    let path = record[first + 2 + second:]
    let (old_path, new_path) = if path.is_empty() {
      (field(), field())
    } else {
      (path, path)
    }
    if added == "-" && removed == "-" {
      consume(old_path, new_path, None)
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
      consume(old_path, new_path, Some((a, d)))
    }
    records += 1
  }
}

///|
async fn parse_diff_numstat(
  raw : Bytes,
) -> Map[String, (Int32?, Int32?, String)] {
  let stats = Map([])
  read_numstat_records(raw, (old_path, new_path, stat) => {
    let key = @crypto.bytes_to_hex_string(old_path.to_owned()) +
      ":" +
      @crypto.bytes_to_hex_string(new_path.to_owned())
    stats[key] = match stat {
      Some((a, d)) => (Some(a), Some(d), "text")
      None => (None, None, "binary")
    }
  })
  stats
}

///|
async fn summarize_numstat(raw : Bytes) -> DiffSummary {
  let mut total_files = 0
  let mut additions = 0L
  let mut deletions = 0L
  let mut binary_files = 0
  read_numstat_records(raw, (_, _, stat) => {
    total_files += 1
    if stat is Some((added, removed)) {
      additions += added.to_int64()
      deletions += removed.to_int64()
    } else {
      binary_files += 1
    }
  })
  {
    total_files,
    additions: Some(additions),
    deletions: Some(deletions),
    binary_files,
  }
}

///|
// A patch page never needs per-file identities or a sorted manifest. Keep a
// reliable raw file count if a previous manifest lacked line statistics.
pub async fn DiffExecutor::patch_summary(
  self : DiffExecutor,
  git_dir : String,
  base_sha : String,
  head_sha : String,
  object_mode~ : GitObjectMode,
) -> DiffSummary {
  guard valid_commit_sha(base_sha) && valid_commit_sha(head_sha) else {
    raise @domain.BadRequest(message="fixed comparison SHAs are required")
  }
  let key = manifest_cache_key(git_dir, base_sha, head_sha, object_mode)
  let partial = if self.cached(key, "manifest") is Some(Manifest(full)) {
    if full.summary.additions is Some(_) && full.summary.deletions is Some(_) {
      return full.summary
    }
    Some(full.summary)
  } else {
    None
  }
  let value = self.compute_cached("summary:" + key, "summary", () => {
    @async.with_timeout(
      2000,
      () => {
        let raw = self.read_numstat(git_dir, base_sha, head_sha, object_mode)
        Summary(summarize_numstat(raw))
      },
      error=DiffFailure("statistics unavailable"),
    )
  }) catch {
    err if @async.is_being_cancelled() => raise err
    err => if partial is Some(summary) { return summary } else { raise err }
  }
  guard value is Summary(summary) else {
    raise DiffFailure("invalid diff cache entry")
  }
  summary
}

///|
fn manifest_cache_key(
  git_dir : String,
  base_sha : String,
  head_sha : String,
  object_mode : GitObjectMode,
) -> String {
  "manifest:" +
  diff_identity(
    ManifestKey(diff_comparison_id(git_dir, base_sha, head_sha, object_mode)),
  )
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
