///|
let git_engine = "git-myers/1"

///|
const GIT_SOURCE_LIMIT = 33554432

///|
// xdiff allocates records for both inputs before emitting any patch bytes.
const GIT_TOTAL_LINE_LIMIT = 524288

///|
const PATCH_LIMIT = 1048576

///|
const TOO_LARGE = "This file is too large to display."

///|
const TOO_MANY_CHANGES = "This file has too many changes to display."

///|
const BAD_PATCH = "Invalid Git diff output. Retry this file."

///|
priv struct DiffTrace {
  git_key : String
  mut engine : String
  mut stage : String
  mut fallback : String?
  mut patch_bytes : Int32?
  mut reused : Bool
}

///|
priv struct DiffSource {
  text : String?
  count : Int32
  eol : String
  newline : Bool?
}

///|
// One batch, including only the sides present in the authorized manifest.
async fn diff_sizes(
  dir : String,
  file : DiffFile,
  object_mode : GitObjectMode,
) -> Map[String, Int32] {
  let ids = []
  for
    (mode, id) in [
      (file.old_mode, file.old_blob),
      (file.new_mode, file.new_blob),
    ] {
    guard mode != "160000" else { raise DiffFailure("submodule") }
    if mode != "000000" {
      guard valid_commit_sha(id) else {
        raise DiffFailure("invalid Git object identity")
      }
      ids.push(id)
    }
  }
  guard !ids.is_empty() else { raise DiffFailure("missing Git blob identity") }
  let output = diff_text(
    bounded_process(
      "git",
      git_args(dir, ["cat-file", "--batch-check"], object_mode~),
      ids.join("\n") + "\n",
      512,
    ),
  )
  parse_blob_sizes(ids, output)
}

///|
fn parse_blob_sizes(
  ids : Array[String],
  output : String,
) -> Map[String, Int32] raise {
  let invalid = DiffFailure("Invalid Git blob metadata. Retry this file.")
  let lines = output.split("\n")
  let sizes = Map([])
  for id in ids {
    guard lines.next() is Some(line) &&
      line.split(" ").collect() is [oid, "blob", length] &&
      oid == id[:] else {
      raise invalid
    }
    let size = @string.parse_int64(length) catch { _ => raise invalid }
    guard size >= 0L && size.to_string()[:] == length else { raise invalid }
    guard size <= GIT_SOURCE_LIMIT.to_int64() else {
      raise DiffFailure(TOO_LARGE)
    }
    sizes[id] = size.to_int()
  }
  guard lines.next() == Some("") && lines.next() is None else { raise invalid }
  sizes
}

///|
// Validate UTF-8 incrementally. The next continuation byte can have a narrower
// range to exclude overlong encodings, surrogates and values above U+10FFFF.
priv struct SourceScan {
  mut bytes : Int32
  mut remaining : Int32
  mut low : Byte
  mut high : Byte
  mut last : Byte
  mut lines : Int32
  mut crlf : Bool
  mut lf : Bool
}

///|
fn SourceScan::new() -> SourceScan {
  {
    bytes: 0,
    remaining: 0,
    low: 128,
    high: 191,
    last: 0,
    lines: 0,
    crlf: false,
    lf: false,
  }
}

///|
fn SourceScan::feed(self : SourceScan, chunk : Bytes) -> Unit raise {
  let invalid = DiffFailure("non-UTF-8 content")
  for i in 0..<chunk.length() {
    let b = chunk[i]
    if self.remaining > 0 {
      guard b >= self.low && b <= self.high else { raise invalid }
      self.remaining -= 1
      self.low = 128
      self.high = 191
    } else if b >= 128 {
      guard b >= 194 && b <= 244 else { raise invalid }
      self.remaining = if b < 224 { 1 } else if b < 240 { 2 } else { 3 }
      match b {
        224 => self.low = 160
        237 => self.high = 159
        240 => self.low = 144
        244 => self.high = 143
        _ => ()
      }
    } else if b == 0 {
      raise DiffFailure("binary file")
    } else if b == 10 {
      self.lines += 1
      if self.last == 13 {
        self.crlf = true
      } else {
        self.lf = true
      }
    }
    self.last = b
  }
  self.bytes += chunk.length()
}

///|
async fn scan_source(
  dir : String,
  id : String,
  size : Int32?,
  object_mode : GitObjectMode,
  retain : Bool,
) -> DiffSource {
  guard size is Some(size) else {
    return { text: None, count: 0, eol: "absent", newline: None, }
  }
  let scan = SourceScan::new()
  let mut next_yield = 131072
  let args = git_args(dir, ["cat-file", "blob", id], object_mode~)
  // Keep only worker-sized inputs. Decode after joining to preserve code
  // points split across reads. Larger inputs retain just the scanner state.
  let bytes : Array[Byte] = Array(capacity=if retain { size } else { 0 })
  ignore(
    bounded_process("git", args, "", size, consume=chunk => {
      scan.feed(chunk)
      if retain {
        bytes.append(chunk.to_array())
      }
      if scan.bytes >= next_yield {
        @async.sleep(0)
        next_yield += 131072
      }
    }),
  )
  guard scan.bytes == size else {
    raise DiffFailure("Incomplete Git blob. Retry this file.")
  }
  guard scan.remaining == 0 else { raise DiffFailure("non-UTF-8 content") }
  let count = scan.lines + (if size > 0 && scan.last != 10 { 1 } else { 0 })
  let source = if retain {
    Some(diff_text(Bytes::from_array(bytes)))
  } else {
    None
  }
  {
    text: source,
    count,
    newline: Some(scan.last == 10),
    eol: if scan.crlf && scan.lf {
      "mixed"
    } else if scan.crlf {
      "crlf"
    } else if scan.lf {
      "lf"
    } else {
      "none"
    },
  }
}

///|
// Git uses the preceding line number for an empty interval. Convert both
// forms to zero-based, end-exclusive offsets before advancing either cursor.
fn patch_range(
  value : StringView,
  prefix : String,
  total : Int32,
) -> (Int32, Int32) raise {
  let invalid = DiffFailure(BAD_PATCH)
  guard value.has_prefix(prefix) else { raise invalid }
  let (first, len) = value[1:].split_once(",").unwrap_or((value[1:], "1"))
  let start = @string.parse_int(first) catch { _ => raise invalid }
  let count = @string.parse_int(len) catch { _ => raise invalid }
  guard start >= 0 &&
    count >= 0 &&
    start.to_string()[:] == first &&
    count.to_string()[:] == len else {
    raise invalid
  }
  let offset = if count == 0 { start } else { start - 1 }
  guard offset >= 0 && offset <= total && count <= total - offset else {
    raise invalid
  }
  (offset, offset + count)
}

///|
fn patch_line(
  number : Int32,
  text : String,
  context~ : Bool = false,
) -> @diff_protocol.Line {
  {
    number,
    segments: [{ kind: if context { "unchanged" } else { "changed" }, text, }],
    intraline: false,
  }
}

///|
// A patch is already byte-bounded. Also bound objects before constructing
// JSON: even an empty segment with its line fields occupies over 72 bytes.
async fn parse_git_patch(
  patch : Bytes,
  old : DiffSource,
  new : DiffSource,
) -> Array[@diff_protocol.Hunk] {
  let invalid = DiffFailure(BAD_PATCH)
  let mut start = 0
  fn next_line() -> BytesView? raise {
    if start == patch.length() {
      return None
    }
    guard patch[start:].find(b"\n") is Some(length) else { raise invalid }
    let line = patch[start:start + length]
    start += length + 1
    Some(line)
  }
  for prefix in ["diff --git ", "index ", "--- ", "+++ "] {
    guard next_line() is Some(line) && diff_text(line).has_prefix(prefix) else {
      raise invalid
    }
  }
  let hunks : Array[@diff_protocol.Hunk] = []
  let mut a = 0
  let mut b = 0
  let mut allocated = 0
  let mut next = next_line()
  while next is Some(header) {
    // Git truncates the optional function name by byte count, possibly
    // splitting a UTF-8 character. Only decode the ranges and patch body.
    guard header.has_prefix(b"@@ -") &&
      header[3:].find(b" @@") is Some(length) &&
      diff_text(header[3:3 + length]).split_once(" ") is Some((left, right)) else {
      raise invalid
    }
    let (x, stop_a) = patch_range(left, "-", old.count)
    let (y, stop_b) = patch_range(right, "+", new.count)
    guard x >= a && y >= b && x - a == y - b else { raise invalid }
    a = x
    b = y
    allocated += stop_a - x + stop_b - y
    guard allocated <= @diff_protocol.result_limit / 72 else {
      raise DiffFailure(TOO_MANY_CHANGES)
    }
    let rows : Array[@diff_protocol.Row] = []
    let mut pair = 0
    let mut changed = false
    let mut adding = false
    next = next_line()
    while a < stop_a || b < stop_b {
      guard next is Some(line) && !line.is_empty() else { raise invalid }
      let prefix = line[0]
      guard prefix == 32 || prefix == 43 || prefix == 45 else { raise invalid }
      let text = diff_text(line[1:])
      if prefix != 43 {
        a += 1
      }
      if prefix != 45 {
        b += 1
      }
      guard a <= stop_a && b <= stop_b else { raise invalid }
      if prefix == 32 {
        rows.push({
          kind: "context",
          old: Some(patch_line(a, text, context=true)),
          new: Some(patch_line(b, text, context=true)),
        })
        pair = rows.length()
        adding = false
      } else if prefix == 45 {
        guard !adding else { raise invalid }
        rows.push({ kind: "change", old: Some(patch_line(a, text)), new: None, })
        changed = true
      } else {
        let value = Some(patch_line(b, text))
        if pair < rows.length() {
          rows[pair] = { ..rows[pair], new: value, }
        } else {
          rows.push({ kind: "change", old: None, new: value, })
        }
        pair += 1
        changed = true
        adding = true
      }
      next = next_line()
      let old_end = prefix != 43 && a == old.count && old.newline == Some(false)
      let new_end = prefix != 45 && b == new.count && new.newline == Some(false)
      guard prefix != 32 || old_end == new_end else { raise invalid }
      if old_end || new_end {
        guard next is Some(marker) && diff_text(marker).has_prefix("\\ ") else {
          raise invalid
        }
        next = next_line()
      }
      if (a + b) % 256 < 2 {
        @async.sleep(0)
      }
    }
    guard changed else { raise invalid }
    hunks.push({ id: "0:\{hunks.length()}", rows, })
  }
  guard !hunks.is_empty() && old.count - a == new.count - b else {
    raise invalid
  }
  hunks
}

///|
fn check_git_line_budget(old_count : Int32, new_count : Int32) -> Unit raise {
  guard old_count + new_count <= GIT_TOTAL_LINE_LIMIT else {
    raise DiffFailure(TOO_LARGE)
  }
}

///|
async fn git_line_document(
  dir : String,
  file : DiffFile,
  object_mode : GitObjectMode,
  old : DiffSource,
  new : DiffSource,
  options : @diff_protocol.Options,
  trace : DiffTrace,
) -> @diff_protocol.Document {
  trace.stage = "patch"
  let hunks : Array[@diff_protocol.Hunk] = if file.old_blob == file.new_blob {
    []
  } else if old.newline is None || new.newline is None {
    let added = old.newline is None
    let source = if added { new } else { old }
    guard source.text is Some(text) &&
      source.count <= @diff_protocol.result_limit / 72 else {
      raise DiffFailure(TOO_MANY_CHANGES)
    }
    let size = @utf8.encode(text).length() + source.count
    trace.patch_bytes = Some(size)
    guard size <= PATCH_LIMIT else { raise DiffFailure(TOO_MANY_CHANGES) }
    let rows : Array[@diff_protocol.Row] = []
    for value in text.split("\n").take(source.count) {
      if rows.length() % 256 == 0 {
        @async.sleep(0)
      }
      let line = Some(patch_line(rows.length() + 1, value.to_owned()))
      rows.push({
        kind: "change",
        old: if added {
          None
        } else {
          line
        },
        new: if added {
          line
        } else {
          None
        },
      })
    }
    [{ id: "0:0", rows, }]
  } else {
    check_git_line_budget(old.count, new.count)
    let context = options.context_lines.unwrap_or(@diff_protocol.context_lines)
    let args = git_args(
      dir,
      [
        "-c",
        "diff.suppressBlankEmpty=false",
        "-c",
        "diff.interHunkContext=0",
        "diff",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "--no-renames",
        "--text",
        "--diff-algorithm=myers",
        "--indent-heuristic",
        "--unified=\{context}",
        file.old_blob,
        file.new_blob,
        "--",
      ],
      object_mode~,
    )
    let patch = bounded_process("git", args, "", PATCH_LIMIT) catch {
      DiffFailure("output limit exceeded") => {
        trace.patch_bytes = Some(PATCH_LIMIT + 1)
        raise DiffFailure(TOO_MANY_CHANGES)
      }
      err => raise err
    }
    trace.patch_bytes = Some(patch.length())
    trace.stage = "parse"
    if patch.is_empty() &&
      object_mode is RespectReplacements &&
      old.count == new.count {
      // Two different IDs can resolve to the same replacement.
      []
    } else {
      parse_git_patch(patch, old, new)
    }
  }
  {
    protocol: @diff_protocol.protocol_version,
    engine: git_engine,
    options,
    kind: "whole",
    status: if hunks.is_empty() {
      "identical"
    } else {
      "changed"
    },
    ignore_reason: None,
    reordered: false,
    old_order: [],
    new_order: [],
    old_eol: old.eol,
    new_eol: new.eol,
    old_final_newline: old.newline,
    new_final_newline: new.newline,
    sections: [
      {
        id: "0",
        kind: "whole",
        old: Some({ start: 1, length: old.count, }),
        new: Some({ start: 1, length: new.count, }),
        old_context: None,
        new_context: None,
        hunks,
        fallbacks: ["large_file"],
      },
    ],
  }
}

///|
async fn DiffExecutor::load_file(
  self : DiffExecutor,
  key : String,
  dir : String,
  file : DiffFile,
  object_mode : GitObjectMode,
  options : @diff_protocol.Options,
  line_options : @diff_protocol.Options,
  trace : DiffTrace,
) -> DiffCacheValue {
  trace.stage = "metadata"
  let sizes = diff_sizes(dir, file, object_mode)
  let large = sizes.values().any(size => size > @diff_protocol.source_limit)
  trace.stage = "source"
  let old = scan_source(
    dir,
    file.old_blob,
    sizes.get(file.old_blob),
    object_mode,
    !large,
  )
  let new = if file.old_blob == file.new_blob {
    old
  } else {
    scan_source(
      dir,
      file.new_blob,
      sizes.get(file.new_blob),
      object_mode,
      !large,
    )
  }
  let document = if large ||
    old.count > @diff_protocol.line_limit ||
    new.count > @diff_protocol.line_limit {
    trace.engine = git_engine
    trace.fallback = Some(if large { "source_bytes" } else { "source_lines" })
    // Different cold requests can discover the same effective engine. Join
    // its admitted job directly, without queueing for a second permit.
    if self.cache.contains(trace.git_key) ||
      self.inflight.contains(trace.git_key) {
      trace.reused = true
      return self.compute_cached(trace.git_key, "file", () => {
        raise DiffFailure("missing shared diff")
      })
    }
    guard self.inflight.get(key) is Some(entry) else {
      raise DiffFailure("cancelled")
    }
    self.inflight[trace.git_key] = entry
    git_line_document(dir, file, object_mode, old, new, line_options, trace)
  } else {
    trace.stage = "worker"
    self.run_worker({
      protocol: @diff_protocol.protocol_version,
      old_path: file.old_path,
      new_path: file.new_path,
      old_source: old.text,
      new_source: new.text,
      options,
    })
  }
  trace.stage = "serialize"
  let serialized = Json(document).stringify()
  let size = @utf8.encode(serialized).length()
  guard size <= @diff_protocol.result_limit else {
    raise DiffFailure(TOO_MANY_CHANGES)
  }
  if trace.engine == git_engine {
    self.output_bytes += size.to_int64()
  }
  Document(serialized)
}
