///|
pub struct BrowseCommit {
  commit : CommitInfo
  tree : String
}

///|
pub struct BrowseRevision {
  rev : String
  path : String
  sha : String?
  refs : Array[(String, String)]
  selected_default_branch : (String, String)?
  link_rev : String
}

///|
async fn browse_git(
  dir : String,
  args : Array[String],
  limit : Int32,
  input~ : String = "",
  keep_prefix~ : Bool = false,
) -> Bytes {
  bounded_process(
    "git",
    git_args(dir, args, object_mode=RawObjects),
    input,
    limit,
    keep_prefix~,
  )
}

///|
priv struct BrowseRef {
  full : String
  name : String
  oid : String
  sha : String?
  nested_tag : Bool
  head : Bool
}

///|
priv struct BrowseRefIndex {
  refs : Array[BrowseRef]
  heads : Map[String, BrowseRef]
  tags : Map[String, BrowseRef]
  head : BrowseRef?
  choices : Array[(String, String)]
  prefix_dirs : Set[String]
  bytes : Int32
}

///|
fn record_ref_prefixes(prefix_dirs : Set[String], name : String) -> Unit {
  let mut offset = 0
  while offset < name.length() {
    match name[offset:].find("/") {
      Some(rel) => {
        let end = offset + rel
        if end > 0 {
          prefix_dirs.insert(name[:end].to_owned())
        }
        offset = end + 1
      }
      None => break
    }
  }
}

///|
fn build_browse_ref_index(refs : Array[BrowseRef]) -> BrowseRefIndex {
  let heads : Map[String, BrowseRef] = Map([])
  let tags : Map[String, BrowseRef] = Map([])
  let prefix_dirs : Set[String] = Set([])
  let mut head : BrowseRef? = None
  for item in refs {
    record_ref_prefixes(prefix_dirs, item.name)
    if item.full.has_prefix("refs/heads/") {
      heads[item.name] = item
      if item.head {
        head = Some(item)
      }
    } else {
      tags[item.name] = item
    }
  }
  let choices = refs.map(item => {
    let prefix = if item.full.has_prefix("refs/heads/") {
      "Branch: "
    } else {
      "Tag: "
    }
    (qualified_picker_rev(item, tags), prefix + item.name)
  })
  let mut bytes = 256 + 16 * refs.capacity() + 16 * choices.capacity()
  for item in refs {
    bytes += 96 +
      browse_string_bytes(item.full) +
      browse_string_bytes(item.name) +
      browse_string_bytes(item.oid) +
      item.sha.map(browse_string_bytes).unwrap_or(0)
  }
  for pair in choices {
    bytes += 32 + browse_string_bytes(pair.0) + browse_string_bytes(pair.1)
  }
  for dir in prefix_dirs {
    bytes += 32 + browse_string_bytes(dir)
  }
  { refs, heads, tags, head, choices, prefix_dirs, bytes, }
}

///|
async fn browse_refs(dir : String) -> BrowseRefIndex {
  let raw = browse_git(
    dir,
    [
      "for-each-ref", "--sort=refname", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(*objectname)%00%(*objecttype)%00%(HEAD)",
      "refs/heads/", "refs/tags/",
    ],
    16777216,
  )
  let refs = []
  for line in @utf8.decode_lossy(raw).split("\n") {
    guard line.split("\u{0}").collect()
      is [full, oid, kind, target, target_kind, head] else {
      continue
    }
    let sha = if kind == "commit" {
      Some(oid.to_owned())
    } else if target_kind == "commit" {
      Some(target.to_owned())
    } else {
      None
    }
    let prefix_length = if full.has_prefix("refs/heads/") { 11 } else { 10 }
    refs.push({
      full: full.to_owned(),
      name: full[prefix_length:].to_owned(),
      oid: oid.to_owned(),
      sha,
      nested_tag: target_kind == "tag",
      head: head == "*",
    })
  }
  build_browse_ref_index(refs)
}

///|
// for-each-ref peels one tag. A nested tag is peeled by its captured object ID
// only when a request actually selects it.
async fn BrowseRef::commit(self : BrowseRef, dir : String) -> String? {
  if self.nested_tag {
    commit_at_ref(dir, self.oid, object_mode=RawObjects)
  } else {
    self.sha
  }
}

///|
async fn hash_loose_ref_tree(
  hasher : @crypto.SHA256,
  dir : String,
  prefix : String,
  remaining : Ref[Int32],
  depth : Int32,
) -> Bool {
  guard depth <= 16 else { return false }
  if !@fs.exists(dir) {
    return true
  }
  let kind = @fs.kind(dir, follow_symlink=false) catch { _ => return false }
  guard kind is Directory else { return false }
  let names = @fs.readdir(
    dir,
    include_hidden=true,
    include_special=false,
    sort=false,
  ) catch {
    _ => return false
  }
  guard names.length() <= remaining.val else { return false }
  remaining.val -= names.length()
  names.sort()
  for name in names {
    if name.has_suffix(".lock") {
      return false
    }
    let child_path = dir + "/" + name
    let rel = prefix + "/" + name
    let child_kind = @fs.kind(child_path, follow_symlink=false) catch {
      _ => return false
    }
    match child_kind {
      Directory =>
        if !hash_loose_ref_tree(hasher, child_path, rel, remaining, depth + 1) {
          return false
        }
      Regular => {
        guard read_bounded_regular_file(child_path, 4096L, verify_regular=false)
          is Some(bytes) else {
          return false
        }
        if bytes.length() >= 4 &&
          bytes[0] == b'r' &&
          bytes[1] == b'e' &&
          bytes[2] == b'f' &&
          bytes[3] == b':' {
          let text = @utf8.decode(bytes) catch { _ => return false }
          let target = text[4:].trim(chars=" \t\r\n")
          if !target.has_prefix("refs/heads/") &&
            !target.has_prefix("refs/tags/") {
            return false
          }
        }
        hasher.update(@utf8.encode("R\u{0}" + rel + "\u{0}"))
        hasher.update(bytes)
        hasher.update(b"\x00")
      }
      _ => return false
    }
  }
  true
}

///|
/// Hash the complete files-backend ref state (HEAD, packed-refs, loose heads & tags).
/// Returns None when refs cannot be safely fingerprinted (in-flight lock files,
/// reftable/worktree repos, symlinks, or unusually large ref sets), falling back
/// to an uncached `git for-each-ref`.
async fn browse_refs_fingerprint(dir : String) -> String? {
  guard is_standard_files_git_dir(dir) else { return None }
  if @fs.exists(dir + "/HEAD.lock") || @fs.exists(dir + "/packed-refs.lock") {
    return None
  }
  guard read_bounded_regular_file(dir + "/HEAD", 4096L) is Some(head_bytes) else {
    return None
  }
  if head_bytes.length() >= 4 &&
    head_bytes[0] == b'r' &&
    head_bytes[1] == b'e' &&
    head_bytes[2] == b'f' &&
    head_bytes[3] == b':' {
    let text = @utf8.decode(head_bytes) catch { _ => return None }
    let target = text[4:].trim(chars=" \t\r\n")
    if !target.has_prefix("refs/heads/") || target == "refs/heads/.invalid" {
      return None
    }
  }
  let hasher = @crypto.SHA256::new()
  hasher.update(b"H\x00")
  hasher.update(head_bytes)
  hasher.update(b"\x00")
  let packed_path = dir + "/packed-refs"
  if @fs.exists(packed_path) {
    let packed_kind = @fs.kind(packed_path, follow_symlink=false) catch {
      _ => return None
    }
    guard packed_kind is Regular else { return None }
    let packed_size = @fs.file_size(packed_path) catch { _ => return None }
    if packed_size <= 65536L {
      let data = @fs.read_file(packed_path) catch { _ => return None }
      let packed_bytes = data.binary()
      guard packed_bytes.length().to_int64() <= 65536L else { return None }
      hasher.update(b"P\x00")
      hasher.update(packed_bytes)
      hasher.update(b"\x00")
    } else {
      let (mtime_s, mtime_ns) = @fs.mtime(packed_path, follow_symlink=false) catch {
        _ => return None
      }
      let (ctime_s, ctime_ns) = @fs.ctime(packed_path, follow_symlink=false) catch {
        _ => return None
      }
      hasher.update(
        @utf8.encode(
          "PM\u{0}\{packed_size}:\{mtime_s}:\{mtime_ns}:\{ctime_s}:\{ctime_ns}\u{0}",
        ),
      )
    }
  } else {
    hasher.update(b"P0\x00")
  }
  let remaining : Ref[Int32] = Ref(4096)
  guard hash_loose_ref_tree(
    hasher,
    dir + "/refs/heads",
    "refs/heads",
    remaining,
    0,
  ) else {
    return None
  }
  guard hash_loose_ref_tree(
    hasher,
    dir + "/refs/tags",
    "refs/tags",
    remaining,
    0,
  ) else {
    return None
  }
  Some(@crypto.bytes_to_hex_string(hasher.finalize()))
}

///|
async fn TreeHistory::load_browse_refs(
  self : TreeHistory,
  dir : String,
) -> BrowseRefIndex {
  match browse_refs_fingerprint(dir) {
    Some(fingerprint) => {
      let value = self.browse_query(
        BrowseRefs(dir, fingerprint),
        deferred=false,
        () => Refs(browse_refs(dir)),
      )
      guard value is Refs(index) else {
        abort("invalid browse refs cache value")
      }
      index
    }
    None => {
      self.front_slots.acquire()
      defer self.front_slots.release()
      browse_refs(dir)
    }
  }
}

///|
async fn[T] TreeHistory::with_front_slot(
  self : TreeHistory,
  action : async () -> T,
) -> T {
  self.front_slots.acquire()
  defer self.front_slots.release()
  action()
}

///|
fn qualified_picker_rev(
  item : BrowseRef,
  tags : Map[String, BrowseRef],
) -> String {
  if tags.contains(item.name) ||
    item.name == "HEAD" ||
    valid_commit_sha(item.name) ||
    item.name.has_prefix("refs/") {
    item.full
  } else {
    item.name
  }
}

///|
pub async fn TreeHistory::refs(
  self : TreeHistory,
  dir : String,
) -> Array[(String, String)] {
  @async.with_timeout(5000, () => self.load_browse_refs(dir).choices)
}

///|
/// Resolve (commit_sha, path) for direct blob downloads without loading the full
/// branch/tag ref list when the caller already pinned an exact commit SHA.
pub async fn TreeHistory::download_revision(
  self : TreeHistory,
  dir : String,
  rev : String,
  path : String,
) -> (String, String) {
  if @domain.valid_repo_path(rev) && valid_commit_sha(rev) {
    let fixed = @async.with_timeout(5000, () => {
      self.with_front_slot(() => commit_at_ref(dir, rev, object_mode=RawObjects))
    })
    if fixed is Some(oid) && oid == rev {
      return (oid, path)
    }
  }
  let revision = self.revision(dir, Some(rev), path~)
  guard revision.sha is Some(sha) else {
    raise @domain.NotFound(message="file not found")
  }
  (sha, revision.path)
}

///|
/// Capture branches and tags once. Resolution by name uses the captured object
/// instead of reading a ref again after it may have moved.
pub async fn TreeHistory::revision(
  self : TreeHistory,
  dir : String,
  selected : String?,
  path~ : String = "",
) -> BrowseRevision {
  @async.with_timeout(5000, () => {
    let index = self.load_browse_refs(dir)
    let refs = index.refs
    let heads = index.heads
    let tags = index.tags
    let head = index.head
    let picker_rev = item => qualified_picker_rev(item, tags)
    let (default_rev, default_sha, head_sha) = if head is Some(item) {
      (picker_rev(item), item.sha, item.sha)
    } else {
      self.with_front_slot(() => {
        let configured = default_ref(dir)
        if commit_at_ref(dir, "HEAD", object_mode=RawObjects) is Some(sha) {
          (configured, Some(sha), Some(sha))
        } else {
          let preferred = ["main", "master"]
            .iter()
            .filter_map(name => heads.get(name))
            .collect()
          let mut fallback = (configured, None)
          for item in [..preferred, ..refs] {
            if item.commit(dir) is Some(sha) {
              fallback = (picker_rev(item), Some(sha))
              break
            }
          }
          (fallback.0, fallback.1, None)
        }
      })
    }
    let selected = selected.filter(@domain.valid_repo_path)
    let original_rev = selected.unwrap_or(default_rev)
    let mut rev = original_rev
    let mut resolved_path = path
    // An actual full commit ID wins over longer slash-containing names.
    let fixed = if selected is Some(_) && valid_commit_sha(rev) {
      self.with_front_slot(() => commit_at_ref(dir, rev, object_mode=RawObjects))
    } else {
      None
    }
    if fixed != Some(rev) && !path.is_empty() {
      let combined = rev + "/" + path
      // Skip scanning all refs when neither rev is a known slash-ref prefix nor
      // combined starts with refs/.
      if combined.has_prefix("refs/") || index.prefix_dirs.contains(rev) {
        let qualified = combined.has_prefix("refs/") &&
          refs
          .iter()
          .any(item => {
            combined == item.full || combined.has_prefix(item.full + "/")
          })
        for item in refs {
          let name = if qualified { item.full } else { item.name }
          guard name.length() > rev.length() else { continue }
          if combined == name {
            rev = name
            resolved_path = ""
          } else if combined.has_prefix(name + "/") {
            rev = name
            resolved_path = combined[name.length() + 1:].to_owned()
          }
        }
      }
    }
    let qualified_ref = if rev.strip_prefix("refs/heads/") is Some(name) {
      heads.get(name.to_owned())
    } else if rev.strip_prefix("refs/tags/") is Some(name) {
      tags.get(name.to_owned())
    } else {
      None
    }
    let named = if qualified_ref is Some(_) {
      qualified_ref
    } else if tags.get(rev) is Some(item) {
      Some(item)
    } else {
      heads.get(rev)
    }
    let sha = if selected is None {
      if named is Some(item) &&
        item.sha != default_sha &&
        default_sha is Some(oid) {
        rev = oid
      }
      default_sha
    } else if fixed is Some(oid) && rev == original_rev {
      Some(oid)
    } else if rev == "HEAD" {
      head_sha
    } else if named is Some(item) {
      if item.nested_tag {
        self.with_front_slot(() => item.commit(dir))
      } else {
        item.sha
      }
    } else if rev == default_rev && default_sha is None {
      None
    } else {
      self.with_front_slot(() => commit_at_ref(dir, rev, object_mode=RawObjects))
    }
    guard sha is Some(_) || (rev == default_rev && default_sha is None) else {
      raise @domain.NotFound(message="revision not found")
    }
    let ambiguous = if rev.has_prefix("refs/") {
      refs
      .iter()
      .any(item => {
        item.name.has_prefix(rev + "/") ||
        item.full.has_prefix(rev + "/") ||
        rev.has_prefix(item.full + "/")
      })
    } else {
      index.prefix_dirs.contains(rev) ||
      (rev.find("/") is Some(slash) && valid_commit_sha(rev[:slash].to_owned()))
    }
    {
      rev,
      path: resolved_path,
      sha,
      refs: index.choices,
      selected_default_branch: if head is Some(branch) &&
        branch.sha is Some(oid) &&
        sha == Some(oid) &&
        (
          rev == "HEAD" ||
          rev == oid ||
          (named is Some(item) && item.full == branch.full)
        ) {
        Some((branch.name, oid))
      } else {
        None
      },
      link_rev: if ambiguous {
        sha.unwrap_or(rev)
      } else {
        rev
      },
    }
  })
}

///|
pub async fn TreeHistory::summary(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  sha : String,
  deferred~ : Bool = false,
) -> BrowseCommit {
  let value = self.browse_query(Commit(repo_id, sha), deferred~, () => {
    let raw = browse_git(
      dir,
      [
        ..path_log_args, "-1", "--format=%H%x00%T%x00%an%x00%ae%x00%cn%x00%ce%x00%ad%x00%s",
        "--date=short", sha, "--",
      ],
      2097152,
    )
    guard @utf8.decode_lossy(raw).split("\u{0}").collect()
      is [
        hash,
        tree,
        author,
        email,
        committer,
        committer_email,
        date,
        subject,
        "",
      ] &&
      hash == sha &&
      valid_commit_sha(tree.to_owned()) else {
      raise InternalFailure(details="invalid Git commit summary")
    }
    Summary({
      commit: {
        hash: sha,
        author: author.to_owned(),
        committer: distinct_committer(author, email, committer, committer_email),
        subject: subject.to_owned(),
        date: date.to_owned(),
      },
      tree: tree.to_owned(),
    })
  })
  guard value is Summary(summary) else { abort("invalid summary cache value") }
  summary
}

///|
pub fn TreeHistory::cached_count(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  sha : String,
) -> Int64? {
  match self.cached(Count(repo_id, sha)) {
    Some(CommitCount(count)) => Some(count)
    _ => None
  }
}

///|
pub async fn TreeHistory::count(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  sha : String,
) -> Int64 {
  let value = self.browse_query(Count(repo_id, sha), deferred=true, () => {
    let raw = browse_git(dir, ["rev-list", "--count", sha, "--"], 128)
    CommitCount(@string.parse_int64(@utf8.decode_lossy(raw).trim().to_owned()))
  })
  guard value is CommitCount(count) else {
    abort("invalid commit count cache value")
  }
  count
}

///|
pub async fn TreeHistory::directory(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  tree : String,
  path : String,
  deferred~ : Bool = false,
) -> Array[TreeEntry] {
  let mut oid = tree
  for name in path.split("/").filter(name => !name.is_empty()) {
    let entries = self.tree_entries(repo_id, dir, oid, deferred~)
    guard entries
      .iter()
      .find_first(entry => {
        entry.path_is_utf8 && entry.kind == "tree" && name == entry.name
      })
      is Some(entry) else {
      raise @domain.NotFound(message="tree not found")
    }
    oid = entry.object_id
  }
  self.tree_entries(repo_id, dir, oid, deferred~)
}

///|
pub fn resolve_relative_symlink_path(
  link_path : String,
  target : String,
) -> String? {
  guard !target.is_empty() &&
    !target.has_prefix("/") &&
    !target.contains("\\") &&
    !target.contains("\r") &&
    !target.contains("\n") &&
    !target.contains("\u{0000}") else {
    return None
  }
  let segments : Array[String] = []
  if link_path.rev_find("/") is Some(index) {
    for part in link_path[:index].split("/") {
      if !part.is_empty() {
        segments.push(part.to_owned())
      }
    }
  }
  for part in target.split("/") {
    let seg = part.to_owned()
    if seg.is_empty() || seg == "." {
      continue
    }
    if seg == ".." {
      guard !segments.is_empty() else { return None }
      ignore(segments.pop())
    } else {
      segments.push(seg)
    }
  }
  Some(segments.join("/"))
}

///|
/// Resolve a Git mode-120000 symlink strictly within `root_tree` without
/// touching the host filesystem. Enforces bounded hops, cycle detection, and
/// rejects absolute or escaping (`..` past root) targets.
pub async fn TreeHistory::resolve_symlink(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  root_tree : String,
  link_path : String,
  entry : TreeEntry,
  max_hops~ : Int32 = 8,
) -> ResolvedSymlink {
  let initial_target = match
    (self.preview(repo_id, dir, entry.object_id, 4096, line_limit=Some(1)) catch {
      _ => None
    }) {
    Some(text) => text
    None => return Broken("")
  }
  let visited : Map[String, Bool] = Map([(link_path, true)])
  let mut current_path = link_path
  let mut current_target = initial_target
  let mut hops = 0
  while hops < max_hops {
    hops += 1
    guard resolve_relative_symlink_path(current_path, current_target)
      is Some(next_path) else {
      return Broken(initial_target)
    }
    if next_path.is_empty() {
      return Directory("")
    }
    if visited.contains(next_path) {
      return Broken(initial_target)
    }
    visited[next_path] = true
    let parts = next_path.split("/").collect()
    let mut tree_oid = root_tree
    let mut redirected = false
    for i, part in parts {
      let entries = self.tree_entries(repo_id, dir, tree_oid, deferred=false) catch {
        _ => return Broken(initial_target)
      }
      let seg = part.to_owned()
      guard entries
        .iter()
        .find_first(item => item.path_is_utf8 && item.name == seg)
        is Some(found) else {
        return Broken(initial_target)
      }
      let is_last = i + 1 == parts.length()
      if is_last {
        if found.kind == "tree" {
          return Directory(next_path)
        }
        if found.is_symlink() {
          match
            (self.preview(
              repo_id,
              dir,
              found.object_id,
              4096,
              line_limit=Some(1),
            ) catch {
              _ => None
            }) {
            Some(chained) => {
              current_path = next_path
              current_target = chained
              redirected = true
              break
            }
            None => return Broken(initial_target)
          }
        }
        if found.kind == "blob" {
          return File(next_path, found)
        }
        return Broken(initial_target)
      }
      if found.kind == "tree" {
        tree_oid = found.object_id
      } else if found.is_symlink() {
        let prefix = parts[:i + 1].map(p => p.to_owned()).join("/")
        let rest = parts[i + 1:].map(p => p.to_owned()).join("/")
        match
          (self.preview(repo_id, dir, found.object_id, 4096, line_limit=Some(1)) catch {
            _ => None
          }) {
          Some(dir_target) => {
            guard resolve_relative_symlink_path(prefix, dir_target)
              is Some(resolved_dir) else {
              return Broken(initial_target)
            }
            current_path = next_path
            current_target = if resolved_dir.is_empty() {
              rest
            } else {
              resolved_dir + "/" + rest
            }
            // Re-resolve from repository root by using empty link_path.
            current_path = ""
            redirected = true
            break
          }
          None => return Broken(initial_target)
        }
      } else {
        return Broken(initial_target)
      }
    }
    if !redirected {
      return Broken(initial_target)
    }
  }
  Broken(initial_target)
}

///|
async fn TreeHistory::tree_entries(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  oid : String,
  deferred~ : Bool,
) -> Array[TreeEntry] {
  let value = self.browse_query(Directory(repo_id, oid), deferred~, () => {
    let raw = browse_git(
      dir,
      ["ls-tree", "-z", "--full-tree", oid, "--"],
      16777216,
    )
    let entries = parse_tree_entries(raw)
    sort_tree_entries(entries)
    Entries(entries)
  })
  guard value is Entries(entries) else { abort("invalid tree cache value") }
  entries
}

///|
pub async fn TreeHistory::files(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  tree : String,
) -> (Array[String], Bool) {
  let value = self.browse_query(FileIndex(repo_id, tree), deferred=true, () => {
    let paths = []
    let truncated = scan_blob_paths(dir, tree, paths)
    Files(paths, truncated)
  })
  guard value is Files(paths, truncated) else {
    abort("invalid file index cache value")
  }
  (paths, truncated)
}

///|
/// Searches files in a tree. Uses the cached prefix index when complete or when
/// `needle` is empty, and falls back to streaming `git ls-tree -r -z` when a
/// large repository exceeds the 5,000-entry prefix cap.
pub async fn TreeHistory::search_files(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  tree : String,
  needle : String,
) -> (Array[String], Bool) {
  let needle = needle.trim().to_owned().to_lower()
  let (index, truncated) = self.files(repo_id, dir, tree)
  if !truncated || needle.is_empty() {
    let matches = if needle.is_empty() {
      index
    } else {
      index.filter(path => path.to_lower().contains(needle))
    }
    return (matches, truncated)
  }
  let value = self.browse_query(
    FileSearch(repo_id, tree, needle),
    deferred=true,
    () => {
      let matches = []
      let search_truncated = search_blob_paths(dir, tree, needle, matches)
      Files(matches, search_truncated)
    },
  ) catch {
    err if @async.is_being_cancelled() => raise err
    _ => Files([], true)
  }
  guard value is Files(matches, search_truncated) else {
    abort("invalid file search cache value")
  }
  (matches, search_truncated)
}

///|
pub async fn TreeHistory::preview(
  self : TreeHistory,
  repo_id : @domain.RepositoryId,
  dir : String,
  blob : String,
  byte_limit : Int32,
  line_limit~ : Int32? = None,
) -> String? {
  let value = self.browse_query(
    Preview(repo_id, blob, byte_limit, line_limit),
    deferred=false,
    () => {
      let bytes = browse_git(
        dir,
        ["cat-file", "blob", blob],
        byte_limit + 1,
        keep_prefix=true,
      )
      if bytes.length() > byte_limit {
        Text(None)
      } else {
        Text(decode_blob_preview(bytes, line_limit))
      }
    },
  )
  guard value is Text(text) else { abort("invalid preview cache value") }
  text
}
