///|
pub type DiffAnchor = @model.DiffAnchor

///|
fn diff_hunk_start(value : String) -> Int64 raise {
  let first = value.split(",").next().unwrap_or("")
  @string.parse_int64(first) catch {
    _ => raise @domain.BadRequest(message="unsupported diff hunk")
  }
}

///|
pub async fn validate_diff_anchor(
  git_dir : String,
  revision : Revision,
  commit : String?,
  path : String,
  side : String,
  start_line : Int64,
  end_line : Int64,
) -> DiffAnchor {
  guard (side == "old" || side == "new") &&
    start_line > 0L &&
    end_line >= start_line &&
    end_line - start_line < @diff_protocol.MAX_INLINE_LINES.to_int64() &&
    end_line <= 1000000000L &&
    !path.is_empty() &&
    path.length() <= 4096 &&
    !path.contains("\u{0000}") else {
    raise @domain.BadRequest(
      message="select 1–\{@diff_protocol.MAX_INLINE_LINES} consecutive lines on one diff side",
    )
  }
  let comparison = revision_comparison(git_dir, revision, commit)
  let diff = anchor_diff(git_dir, comparison.base_sha, comparison.head_sha)
  let anchor : DiffAnchor = {
    commit_sha: commit.unwrap_or(""),
    base_sha: comparison.base_sha,
    head_sha: comparison.head_sha,
    old_path: "",
    new_path: "",
    side,
    start_line,
    end_line,
    context: "",
  }
  diff.position(anchor, path, start_line)
}

///|
priv struct AnchorDiff {
  paths : Map[(String, String), Int32]
  files : Array[(String, String, StringView)]
  lines : Map[(Int32, String), Map[Int64, (Int32, StringView)]]
}

///|
async fn anchor_diff(dir : String, base : String, head : String) -> AnchorDiff {
  let args = [
    "--no-replace-objects", "diff", "--no-color", "--no-ext-diff", "--no-textconv",
    "--find-renames",
  ]
  let names = merge_git(dir, [..args, "--name-status", "-z", base, head, "--"])
  let patch = merge_git(
    dir,
    [..args, "--unified=\{@diff_protocol.context_lines}", base, head, "--"],
  )
  let patches = patch.split("\ndiff --git ").collect()
  let fields = names.split("\u{0000}").map(s => s.to_owned()).collect()
  let diff : AnchorDiff = { paths: Map([]), files: [], lines: Map([]), }
  let mut i = 0
  while i + 1 < fields.length() {
    let status = fields[i]
    let path = fields[i + 1]
    i += 2
    let old = if status == "A" { "" } else { path }
    let new = if status.has_prefix("R") || status.has_prefix("C") {
      guard i < fields.length() else {
        raise @domain.BadRequest(message="unsupported diff paths")
      }
      i += 1
      fields[i - 1]
    } else if status == "D" {
      ""
    } else {
      path
    }
    let index = diff.files.length()
    guard index < patches.length() else {
      raise @domain.BadRequest(message="unsupported diff layout")
    }
    if !old.is_empty() {
      diff.paths[("old", old)] = index
    }
    if !new.is_empty() {
      diff.paths[("new", new)] = index
    }
    diff.files.push((old, new, patches[index]))
  }
  guard diff.files.is_empty() || diff.files.length() == patches.length() else {
    raise @domain.BadRequest(message="unsupported diff layout")
  }
  diff
}

///|
fn AnchorDiff::position(
  self : AnchorDiff,
  original : DiffAnchor,
  path : String,
  start : Int64,
) -> DiffAnchor raise {
  let side = original.side
  guard self.paths.get((side, path)) is Some(index) else {
    raise @domain.BadRequest(
      message="file is not present on the selected diff side",
    )
  }
  let (old_path, new_path, patch) = self.files[index]
  let lines = match self.lines.get((index, side)) {
    Some(lines) => lines
    None => {
      let lines = hunk_lines(patch, side)
      self.lines[(index, side)] = lines
      lines
    }
  }
  let end_line = start + original.end_line - original.start_line
  let context = anchor_context(lines, start, end_line)
  { ..original, old_path, new_path, start_line: start, end_line, context, }
}

///|
fn hunk_lines(
  patch : StringView,
  side : String,
) -> Map[Int64, (Int32, StringView)] raise {
  let lines = Map([])
  let mut old = 0L
  let mut new = 0L
  let mut hunk = 0
  for line in patch.split("\n") {
    if line.has_prefix("@@ ") {
      let parts = line.split(" ").take(3).collect()
      guard parts.length() == 3 else {
        raise @domain.BadRequest(message="unsupported diff hunk")
      }
      old = diff_hunk_start(parts[1][1:].to_owned())
      new = diff_hunk_start(parts[2][1:].to_owned())
      hunk += 1
    } else if hunk > 0 &&
      (line.has_prefix(" ") || line.has_prefix("+") || line.has_prefix("-")) {
      if side == "old" && !line.has_prefix("+") {
        lines[old] = (hunk, line)
      }
      if side == "new" && !line.has_prefix("-") {
        lines[new] = (hunk, line)
      }
      if !line.has_prefix("+") {
        old += 1L
      }
      if !line.has_prefix("-") {
        new += 1L
      }
    }
  }
  lines
}

///|
fn anchor_context(
  lines : Map[Int64, (Int32, StringView)],
  start : Int64,
  end : Int64,
) -> String raise {
  let snippet = StringBuilder()
  let mut selected = 0
  for number = start; number <= end; number = number + 1L {
    guard lines.get(number) is Some((hunk, line)) else {
      raise @domain.BadRequest(
        message="line range is not present in the displayed text diff",
      )
    }
    guard selected == 0 || selected == hunk else {
      raise @domain.BadRequest(
        message="range must stay within one displayed diff hunk",
      )
    }
    selected = hunk
    snippet.write_string("\{number}: ")
    for ch in line[1:].iter().take(120) {
      snippet.write_char(ch)
    }
    if line.length() > 121 {
      snippet.write_string("…")
    }
    snippet.write_char('\n')
  }
  snippet.to_string()
}

///|
priv struct IndexedBlob {
  lines : Array[StringView]
  offsets : Map[StringView, Array[Int32]]
}

///|
async fn read_anchor_blob(dir : String, spec : String) -> IndexedBlob? {
  let (status, text) = merge_git_command(
    dir,
    ["--no-replace-objects", "cat-file", "blob", spec],
    strict_utf8=true,
    stdout_only=true,
    limit=524288,
  )
  guard status == 0 && !text.contains("\u{0000}") else { return None }
  let lines = text.split("\n").take(50001).collect()
  guard lines.length() <= 50000 else { return None }
  let offsets : Map[StringView, Array[Int32]] = Map([])
  for i, line in lines {
    offsets.get_or_init(line, () => []).push(i)
  }
  Some({ lines, offsets, })
}

///|
// Search only offsets matching the first line. Require uniqueness on both sides.
fn locate_range(
  old : IndexedBlob,
  new : IndexedBlob,
  start : Int64,
  end : Int64,
) -> Int64? {
  guard end.to_int() <= old.lines.length() else { return None }
  let count = (end - start).to_int() + 1
  let first = start.to_int() - 1
  let mut result = None
  for blob in [old, new] {
    let mut found = None
    guard blob.offsets.get(old.lines[first]) is Some(candidates) else {
      return None
    }
    for i in candidates {
      if i + count > blob.lines.length() {
        break
      }
      if blob.lines[i:i + count] == old.lines[first:first + count] {
        if found is Some(_) {
          return None
        }
        found = Some(i.to_int64() + 1L)
      }
    }
    guard found is Some(_) else { return None }
    result = found
  }
  result
}

///|
async fn changed_paths(
  dir : String,
  before : String,
  after : String,
) -> Map[String, String] {
  let paths = Map([])
  if before == after {
    return paths
  }
  let (code, names) = merge_git_command(
    dir,
    [
      "--no-replace-objects", "diff", "--no-ext-diff", "--no-textconv", "--name-status",
      "-z", "--find-renames", "-l500", before, after, "--",
    ],
    strict_utf8=true,
    stdout_only=true,
    limit=262144,
  )
  guard code == 0 else {
    raise InternalFailure(details="could not compare discussion paths")
  }
  let fields = names.split("\u{0000}").map(s => s.to_owned()).collect()
  let mut i = 0
  while i + 1 < fields.length() {
    let kind = fields[i]
    let name = fields[i + 1]
    i += 2
    if kind.has_prefix("R") || kind.has_prefix("C") {
      guard i < fields.length() else { raise Failure(message="invalid rename") }
      if kind.has_prefix("R") {
        paths[name] = fields[i]
      }
      i += 1
    } else if kind != "M" {
      paths[name] = ""
    }
  }
  paths
}

///|
pub async fn remap_anchors(
  dir : String,
  base : String,
  head : String,
  anchors : Array[(Int64, DiffAnchor)],
) -> Array[(Int64, DiffAnchor)] {
  let groups : Map[(String, String), Map[String, Array[(Int64, DiffAnchor)]]] = Map([],
  )
  for (id, a) in anchors {
    if (a.side != "new" && a.side != "old") ||
      !a.commit_sha.is_empty() ||
      !valid_commit_sha(a.head_sha) ||
      !valid_commit_sha(a.base_sha) ||
      (a.head_sha == head && a.base_sha == base) ||
      a.start_line < 1L ||
      a.end_line < a.start_line ||
      a.end_line > 50000L ||
      a.end_line - a.start_line >= @diff_protocol.MAX_INLINE_LINES.to_int64() {
      continue
    }
    let (before, after, path) = if a.side == "new" {
      (a.head_sha, head, a.new_path)
    } else {
      (a.base_sha, base, a.old_path)
    }
    if path.is_empty() || path.length() > 4096 || path.contains("\u{0000}") {
      continue
    }
    groups
    .get_or_init((before, after), () => Map([]))
    .get_or_init(path, () => [])
    .push((id, a))
  }
  if groups.is_empty() {
    return []
  }
  let diff = anchor_diff(dir, base, head)
  let mapped = []
  for pair, files in groups {
    let (before, after) = pair
    let paths = changed_paths(dir, before, after) catch {
      Failure(_) => continue
      err => raise err
    }
    for path, items in files {
      let current = paths.get(path).unwrap_or(path)
      if current.is_empty() {
        continue
      }
      let blobs = if before != after {
        try {
          guard read_anchor_blob(dir, "\{before}:\{path}") is Some(old) &&
            read_anchor_blob(dir, "\{after}:\{current}") is Some(new) else {
            continue
          }
          Some((old, new))
        } catch {
          Failure(_) => continue
          err => raise err
        }
      } else {
        None
      }
      let matches : Map[(Int64, Int64), Int64?] = Map([])
      for (id, a) in items {
        @async.pause()
        let line = match blobs {
          None => Some(a.start_line)
          Some((old, new)) =>
            matches.get_or_init((a.start_line, a.end_line), () => {
              locate_range(old, new, a.start_line, a.end_line)
            })
        }
        guard line is Some(start) else { continue }
        let position = diff.position(
          { ..a, base_sha: base, head_sha: head, },
          current,
          start,
        ) catch {
          @domain.BadRequest(_) => continue
          err => raise err
        }
        mapped.push((id, position))
      }
    }
  }
  mapped
}
