///|
pub(all) enum GitObjectMode {
  RespectReplacements
  RawObjects
}

///|
fn GitObjectMode::args(
  self : GitObjectMode,
  args : Array[String],
) -> Array[String] {
  match self {
    RespectReplacements => args
    RawObjects => ["--no-replace-objects", ..args]
  }
}

///|
pub fn git_args(
  git_dir : String,
  args : Array[String],
  object_mode~ : GitObjectMode = RespectReplacements,
) -> Array[String] {
  ["--no-pager", "--git-dir=\{git_dir}", ..object_mode.args(args)]
}

///|
pub(all) suberror GitError {
  GitCommandFailed(code~ : Int32, output~ : String)
}

///|
pub impl Show for GitError with fn output(self, logger) {
  let GitCommandFailed(code~, output~) = self
  logger.write_string("Git exited with status \{code}: \{output}")
}

///|
pub async fn run_git(
  git_dir : String,
  args : Array[String],
  object_mode~ : GitObjectMode = RespectReplacements,
) -> String {
  let full_args = git_args(git_dir, args, object_mode~)
  let (code, output) = @process.collect_output_merged("git", full_args)
  let output = output.text() catch {
    _ => output.binary().to_unchecked_string()
  }
  guard code == 0 else { raise GitCommandFailed(code~, output~) }
  output
}

///|
async fn is_standard_files_git_dir(git_dir : String) -> Bool {
  let objects_dir = (@fs.kind(git_dir + "/objects", follow_symlink=false) catch {
      _ => return false
    })
    is Directory
  let refs_dir = (@fs.kind(git_dir + "/refs", follow_symlink=false) catch {
      _ => return false
    })
    is Directory
  objects_dir &&
  refs_dir &&
  !@fs.exists(git_dir + "/reftable") &&
  !@fs.exists(git_dir + "/commondir")
}

///|
async fn read_bounded_regular_file(
  path : String,
  max_bytes : Int64,
  verify_regular~ : Bool = true,
) -> Bytes? {
  if verify_regular {
    let kind = @fs.kind(path, follow_symlink=false) catch { _ => return None }
    guard kind is Regular else { return None }
  }
  let size = @fs.file_size(path) catch { _ => return None }
  guard size <= max_bytes else { return None }
  let data = @fs.read_file(path) catch { _ => return None }
  let bytes = data.binary()
  guard bytes.length().to_int64() <= max_bytes else { return None }
  Some(bytes)
}

///|
fn is_simple_branch_ref(branch : StringView) -> Bool {
  guard !branch.is_empty() &&
    branch != ".invalid" &&
    !branch.has_prefix("/") &&
    !branch.has_suffix("/") &&
    !branch.has_prefix(".") &&
    !branch.has_suffix(".") &&
    !branch.has_suffix(".lock") &&
    !branch.contains("//") &&
    !branch.contains("/.") &&
    !branch.contains("./") &&
    !branch.contains("..") &&
    !branch.contains("@{") else {
    return false
  }
  for ch in branch {
    let code = ch.to_int()
    if code <= 0x20 ||
      code == 0x7f ||
      ch == '~' ||
      ch == '^' ||
      ch == ':' ||
      ch == '?' ||
      ch == '*' ||
      ch == '[' ||
      ch == '\\' {
      return false
    }
  }
  true
}

///|
async fn read_head_default_ref(git_dir : String) -> String? {
  guard is_standard_files_git_dir(git_dir) else { return None }
  guard read_bounded_regular_file(git_dir + "/HEAD", 4096L) is Some(bytes) else {
    return None
  }
  let raw = @utf8.decode(bytes) catch { _ => return None }
  let line = match raw.strip_suffix("\n") {
    Some(without_lf) => without_lf.strip_suffix("\r").unwrap_or(without_lf)
    None => raw[:]
  }
  guard !line.contains("\n") && !line.contains("\r") && !line.contains("\u{0}") else {
    return None
  }
  if line.strip_prefix("ref:") is Some(rest) {
    let target = rest.trim(chars=" \t")
    if target.strip_prefix("refs/heads/") is Some(branch) {
      if is_simple_branch_ref(branch) {
        return Some(branch.to_owned())
      }
      return None
    }
    if target.strip_prefix("refs/") is Some(other) &&
      is_simple_branch_ref(other) {
      return Some("HEAD")
    }
    return None
  }
  if valid_commit_sha(line.trim(chars=" \t").to_owned()) {
    return Some("HEAD")
  }
  None
}

///|
pub async fn default_ref(git_dir : String) -> String {
  if read_head_default_ref(git_dir) is Some(branch) {
    return branch
  }
  let out = run_git(git_dir, ["symbolic-ref", "--quiet", "HEAD"]) catch {
    GitCommandFailed(code=1, ..) => return "HEAD"
    err => raise err
  }
  let lines = @domain.split_lines(out)
  match lines.get(0) {
    Some(line) if line.has_prefix("refs/heads/") => line[11:].to_owned()
    _ => "HEAD"
  }
}

///|
pub async fn is_unborn_default_ref(git_dir : String, rev : String) -> Bool {
  rev == resolve_ref(git_dir, None) && commit_at_ref(git_dir, rev) is None
}

///|
pub async fn commit_at_ref(
  git_dir : String,
  rev : String,
  object_mode~ : GitObjectMode = RespectReplacements,
) -> String? {
  let (code, output, diagnostic) = @process.collect_output(
    "git",
    git_args(
      git_dir,
      [
        "rev-parse",
        "--verify",
        "--quiet",
        "--end-of-options",
        rev + "^{commit}",
      ],
      object_mode~,
    ),
  )
  if code == 1 {
    return None
  }
  guard code == 0 else {
    raise GitCommandFailed(code~, output=diagnostic.text())
  }
  Some(output.text().trim().to_owned())
}

///|
pub async fn resolve_ref(git_dir : String, rev : String?) -> String {
  match rev {
    Some(v) if @domain.valid_repo_path(v) => v
    _ => {
      let configured = default_ref(git_dir)
      if commit_at_ref(git_dir, "HEAD") is Some(sha) {
        // A same-named tag must not shadow the branch selected by HEAD.
        return if configured == "HEAD" ||
          commit_at_ref(git_dir, configured) == Some(sha) {
          configured
        } else {
          sha
        }
      }
      // Browsing is read-only: choose a usable public ref without rewriting
      // HEAD or falling back to hidden pipeline/merge retention refs.
      for ref_prefix in ["refs/heads/", "refs/tags/"] {
        let names = @domain.split_lines(
          run_git(git_dir, [
            "for-each-ref", "--sort=refname", "--format=%(refname:strip=2)", ref_prefix,
          ]),
        )
        let preferred = if ref_prefix == "refs/heads/" {
          ["main", "master"]
        } else {
          []
        }
        let candidates = [
          ..preferred.filter(name => names.contains(name)),
          ..names.filter(name => !preferred.contains(name)),
        ]
        for name in candidates {
          if commit_at_ref(git_dir, ref_prefix + name) is Some(sha) {
            return if commit_at_ref(git_dir, name) == Some(sha) {
              name
            } else {
              sha
            }
          }
        }
      }
      configured
    }
  }
}

///|
pub async fn resolve_ref_path(
  git_dir : String,
  rev : String,
  path : String,
) -> (String, String) {
  // A complete object ID already provides an unambiguous URL boundary.
  if valid_commit_sha(rev) && commit_at_ref(git_dir, rev) == Some(rev) {
    return (rev, path)
  }
  let combined = "\{rev}/\{path}"
  let refs = run_git(git_dir, [
    "for-each-ref", "--format=%(refname:strip=2)", "refs/heads/", "refs/tags/",
  ])
  let mut matched_ref = rev
  let mut matched_path = path
  // URL segments do not mark where a slash-containing ref ends. Prefer the
  // longest named ref; otherwise preserve single-segment revisions such as HEAD.
  for candidate in @domain.split_lines(refs) {
    if candidate.length() > matched_ref.length() {
      if combined == candidate {
        matched_ref = candidate
        matched_path = ""
      } else if combined.has_prefix("\{candidate}/") {
        matched_ref = candidate
        matched_path = combined[candidate.length() + 1:].to_owned()
      }
    }
  }
  (matched_ref, matched_path)
}

///|
pub async fn is_directory(path : String) -> Bool {
  try @fs.kind(path) catch {
    _ => false
  } noraise {
    kind => kind is Directory
  }
}

///|
pub async fn list_repositories(root : String) -> Array[@domain.RepoId] {
  let repos : Array[@domain.RepoId] = []
  let owners = @fs.readdir(root, sort=true) catch { _ => [] }
  owners.sort()
  for owner in owners {
    let owner_dir = "\{@domain.trim_trailing_slash(root)}/\{owner}"
    if @domain.valid_repo_owner(owner) && is_directory(owner_dir) {
      let names = @fs.readdir(owner_dir, sort=true) catch { _ => [] }
      names.sort()
      for dir in names {
        if @domain.strip_git_suffix(dir) is Some(name) &&
          @domain.valid_segment(name) &&
          @fs.exists("\{owner_dir}/\{dir}/HEAD") {
          repos.push({ owner, name, })
        }
      }
    }
  }
  repos
}

///|
// Escaped names are display-only. Their identity is always derived from bytes.
fn display_git_path(bytes : BytesView) -> (String, Bool) {
  (@utf8.decode(bytes), false) catch {
    _ => {
      let display = StringBuilder()
      display.write_char('"')
      for byte in bytes {
        if byte >= 0x20 && byte <= 0x7e && byte != b'"' && byte != b'\\' {
          display.write_char(byte.to_int().unsafe_to_char())
        } else {
          display.write_string("\\x")
          display.write_string(
            @crypto.bytes_to_hex_string(Bytes::from_array([byte])),
          )
        }
      }
      display.write_char('"')
      (display.to_string(), true)
    }
  }
}

///|
fn parse_tree_entry(record : BytesView) -> TreeEntry? {
  guard record.find(b"\t") is Some(separator) else { return None }
  let meta = @utf8.decode(record[:separator]) catch { _ => return None }
  guard meta.split(" ").collect() is [mode, kind, object_id] else {
    return None
  }
  let (name, escaped) = display_git_path(record[separator + 1:])
  Some({
    mode: mode.to_owned(),
    kind: kind.to_owned(),
    object_id: object_id.to_owned(),
    name,
    path_is_utf8: !escaped,
  })
}

///|
pub async fn list_tree(
  git_dir : String,
  rev : String,
  path : String,
) -> Array[TreeEntry] {
  let spec = if path.is_empty() { rev } else { "\{rev}:\{path}" }
  let (code, output, diagnostic) = @process.collect_output(
    "git",
    git_args(git_dir, ["ls-tree", "-z", "--full-tree", "--", spec]),
  )
  guard code == 0 else {
    raise GitCommandFailed(
      code~,
      output=@utf8.decode_lossy(diagnostic.binary()),
    )
  }
  let entries = parse_tree_entries(output.binary())
  sort_tree_entries(entries)
  entries
}

///|
fn sort_tree_entries(entries : Array[TreeEntry]) -> Unit {
  entries.sort_by((left, right) => {
    if left.kind == "tree" && right.kind != "tree" {
      -1
    } else if left.kind != "tree" && right.kind == "tree" {
      1
    } else {
      left.name.lexical_compare(right.name)
    }
  })
}

///|
fn parse_tree_entries(raw : Bytes) -> Array[TreeEntry] {
  let entries : Array[TreeEntry] = []
  let mut start = 0
  for index, byte in raw {
    if byte == 0 {
      if parse_tree_entry(raw[start:index]) is Some(entry) {
        entries.push(entry)
      }
      start = index + 1
    }
  }
  entries
}

///|
pub async fn find_blob_paths(
  git_dir : String,
  sha : String,
) -> (Array[String], Bool) {
  let paths = []
  let truncated = @async.with_timeout(5000, () => {
    scan_blob_paths(git_dir, sha, paths)
  }) catch {
    _ => true
  }
  (paths, truncated)
}

///|
fn ascii_lower(b : Byte) -> Byte {
  if b >= b'A' && b <= b'Z' {
    (b.to_int() + 32).to_byte()
  } else {
    b
  }
}

///|
fn ascii_needle_bytes(needle : String) -> FixedArray[Byte]? {
  let out = FixedArray::make(needle.length(), b'\x00')
  for i in 0..<needle.length() {
    let u = needle.code_unit_at(i).to_int()
    if u >= 128 {
      return None
    }
    out[i] = ascii_lower(u.to_byte())
  }
  Some(out)
}

///|
fn record_contains_ascii(
  record : Array[Byte],
  needle : FixedArray[Byte],
) -> Bool {
  let nlen = needle.length()
  if nlen == 0 {
    return true
  }
  let mut start = -1
  for i, byte in record {
    if byte == b'\t' {
      start = i + 1
      break
    }
  }
  if start < 0 || record.length() - start < nlen {
    return false
  }
  for i = start; i <= record.length() - nlen; i = i + 1 {
    if ascii_lower(record[i]) != needle[0] {
      continue
    }
    let mut j = 1
    while j < nlen && ascii_lower(record[i + j]) == needle[j] {
      j += 1
    }
    if j == nlen {
      return true
    }
  }
  false
}

///|
async fn stream_blob_paths(
  git_dir : String,
  tree : String,
  paths : Array[String],
  byte_limit : Int32,
  match_limit : Int32,
  needle : String?,
) -> Bool {
  let ascii_needle = match needle {
    Some(q) => ascii_needle_bytes(q)
    None => None
  }
  let (reader, stdout) = @process.read_from_process()
  defer reader.close()
  @async.with_task_group(group => {
    let child = @process.spawn(
      group,
      "git",
      git_args(
        git_dir,
        ["ls-tree", "-r", "-z", tree, "--"],
        object_mode=RawObjects,
      ),
      stdin=@process.redirect_from_file("/dev/null"),
      stdout~,
      stderr=@process.redirect_to_file("/dev/null"),
      cancel_handler=@process.hard_cancel(),
    )
    let record : Array[Byte] = []
    let mut remaining = byte_limit
    let mut since_yield = 0
    while reader.read_some(max_len=16384) is Some(chunk) {
      since_yield += chunk.length()
      for byte in chunk {
        if remaining == 0 {
          group.return_immediately(true)
        }
        remaining -= 1
        if byte != 0 {
          record.push(byte)
          continue
        }
        let maybe_match = match ascii_needle {
          Some(bytes) => record_contains_ascii(record, bytes)
          None => true
        }
        if maybe_match &&
          parse_tree_entry(Bytes::from_array(record)[:]) is Some(entry) &&
          entry.kind == "blob" &&
          entry.path_is_utf8 &&
          @domain.valid_repo_path(entry.name) &&
          (needle is None || entry.name.to_lower().contains(needle.unwrap())) {
          if paths.length() == match_limit {
            group.return_immediately(true)
          }
          paths.push(entry.name)
        }
        record.clear()
      }
      // Yield periodically while draining large ls-tree pipes so concurrent
      // foreground requests (such as blob previews) never stall on the loop.
      if since_yield >= 65536 {
        since_yield = 0
        @async.sleep(0)
      }
    }
    guard child.wait() == 0 else {
      raise InternalFailure(details="Git file index failed")
    }
    false
  })
}

///|
async fn scan_blob_paths(
  git_dir : String,
  tree : String,
  paths : Array[String],
) -> Bool {
  stream_blob_paths(git_dir, tree, paths, 2097152, 5000, None)
}

///|
async fn search_blob_paths(
  git_dir : String,
  tree : String,
  needle : String,
  matches : Array[String],
) -> Bool {
  stream_blob_paths(git_dir, tree, matches, 67108864, 1000, Some(needle))
}

///|
pub async fn read_blob(git_dir : String, rev : String, path : String) -> String {
  run_git(git_dir, ["cat-file", "blob", "\{rev}:\{path}"])
}

///|
// Git signatures are claims, independent of the server's merge actor.
// Keep the addresses local to this comparison, including in cached summaries.
fn distinct_committer(
  author : StringView,
  email : StringView,
  committer : StringView,
  committer_email : StringView,
) -> String? {
  if author == committer && email == committer_email {
    None
  } else {
    Some(committer.to_owned())
  }
}
