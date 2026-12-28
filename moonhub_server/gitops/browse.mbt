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
async fn browse_refs(dir : String) -> Array[BrowseRef] {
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
  refs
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
/// Capture branches and tags once. Resolution by name uses the captured object
/// instead of reading a ref again after it may have moved.
pub async fn TreeHistory::revision(
  self : TreeHistory,
  dir : String,
  selected : String?,
  path~ : String = "",
) -> BrowseRevision {
  @async.with_timeout(5000, () => {
    self.front_slots.acquire()
    defer self.front_slots.release()
    let refs = browse_refs(dir)
    let heads : Map[String, BrowseRef] = Map([])
    let tags : Map[String, BrowseRef] = Map([])
    let mut head = None
    for item in refs {
      if item.full.has_prefix("refs/heads/") {
        heads[item.name] = item
        if item.head {
          head = Some(item)
        }
      } else {
        tags[item.name] = item
      }
    }
    let picker_rev = fn(item : BrowseRef) {
      // Qualify tags and any branch whose short name can resolve elsewhere.
      if tags.contains(item.name) ||
        item.name == "HEAD" ||
        valid_commit_sha(item.name) ||
        item.name.has_prefix("refs/") {
        item.full
      } else {
        item.name
      }
    }
    let (default_rev, default_sha, head_sha) = if head is Some(item) {
      (picker_rev(item), item.sha, item.sha)
    } else {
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
    }
    let selected = selected.filter(@domain.valid_repo_path)
    let original_rev = selected.unwrap_or(default_rev)
    let mut rev = original_rev
    let mut resolved_path = path
    // An actual full commit ID wins over longer slash-containing names.
    let fixed = if selected is Some(_) && valid_commit_sha(rev) {
      commit_at_ref(dir, rev, object_mode=RawObjects)
    } else {
      None
    }
    if fixed != Some(rev) && !path.is_empty() {
      let combined = rev + "/" + path
      // A short branch name can itself start with refs/heads/ or refs/tags/.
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
      item.commit(dir)
    } else if rev == default_rev && default_sha is None {
      None
    } else {
      commit_at_ref(dir, rev, object_mode=RawObjects)
    }
    guard sha is Some(_) || (rev == default_rev && default_sha is None) else {
      raise @domain.NotFound(message="revision not found")
    }
    let choices = []
    for item in refs {
      let prefix = if item.full.has_prefix("refs/heads/") {
        "Branch: "
      } else {
        "Tag: "
      }
      choices.push((picker_rev(item), prefix + item.name))
    }
    let ambiguous = refs
      .iter()
      .any(item => {
        item.name.has_prefix(rev + "/") ||
        item.full.has_prefix(rev + "/") ||
        (rev.has_prefix("refs/") && rev.has_prefix(item.full + "/"))
      }) ||
      (rev.find("/") is Some(slash) && valid_commit_sha(rev[:slash].to_owned()))
    {
      rev,
      path: resolved_path,
      sha,
      refs: choices,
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
