///|
const CONTENT_PAGE_SIZE : Int32 = 50

///|
const CONTENT_FILE_LIMIT : Int32 = 262144

///|
pub(all) enum ContentRequest {
  Branches(Int64)
  Tree(String?, String, Int64)
  File(String?, String)
  Log(String?, Int64)
}

///|
pub(all) enum RepositoryContent {
  Branches(@v1.BranchPage)
  Tree(@v1.RepositoryTree)
  File(@v1.RepositoryFile)
  Log(@v1.CommitPage)
}

///|
pub impl ToJson for RepositoryContent with fn to_json(self) {
  match self {
    Branches(page) => ToJson::to_json(page)
    Tree(page) => ToJson::to_json(page)
    File(file) => ToJson::to_json(file)
    Log(page) => ToJson::to_json(page)
  }
}

///|
pub async fn read_repository_content(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  scope : RepositoryScope,
  request : ContentRequest,
) -> RepositoryContent {
  let (reader, git_dir) = open_repository_read(pool, root, Some(actor), scope)
  defer reader.close()
  let result : RepositoryContent = match request {
    Branches(page) => {
      let offset = content_offset(page)
      let branches = @gitops.content_branches(git_dir)
      let default_branch = @gitops.default_ref(git_dir)
      let (items, has_more) = content_page(branches, offset)
      Branches({
        default_branch: Nullable(
          if default_branch == "HEAD" {
            None
          } else {
            Some(default_branch)
          },
        ),
        items: items.map(pair => {
          name: pair.0,
          sha: @v1.CommitId::parse(pair.1),
        }),
        has_more,
      })
    }
    Tree(revision, path, page) => {
      let offset = content_offset(page)
      validate_content_path(path, root_allowed=true)
      let sha = resolve_content_ref(pool, scope, git_dir, revision)
      let entries = match sha {
        Some(commit) =>
          match @gitops.content_tree(git_dir, commit, path) {
            Some(entries) => entries
            None => raise @domain.NotFound(message="directory not found")
          }
        None if path.is_empty() => []
        None => raise @domain.NotFound(message="directory not found")
      }
      let (items, has_more) = content_page(entries, offset)
      Tree({
        sha: Nullable(sha.map(@v1.CommitId::parse)),
        path,
        items: items.map(entry => {
          name: entry.name,
          kind: @v1.TreeEntryKind::parse(entry.kind),
          sha: @v1.GitObjectId::parse(entry.object_id),
        }),
        has_more,
      })
    }
    File(revision, path) => {
      validate_content_path(path, root_allowed=false)
      guard resolve_content_ref(pool, scope, git_dir, revision) is Some(sha) &&
        @gitops.lookup_blob(git_dir, sha, path) is Some(blob) else {
        raise @domain.NotFound(message="file not found")
      }
      guard blob.size <= CONTENT_FILE_LIMIT.to_int64() else {
        raise @domain.BadRequest(message="file exceeds the 256 KiB read limit")
      }
      let bytes = blob.read_bytes(CONTENT_FILE_LIMIT)
      let text = if bytes.iter().any(byte => byte == 0) {
        None
      } else {
        Some(@utf8.decode(bytes)) catch {
          @utf8.Malformed::_ => None
        }
      }
      let (encoding, content) = match text {
        Some(value) => ("utf-8", value)
        None => ("base64", @base64.encode(bytes))
      }
      File({
        sha: @v1.CommitId::parse(sha),
        path,
        size: @v1.Count::new(blob.size),
        encoding: @v1.FileEncoding::parse(encoding),
        content,
      })
    }
    Log(revision, page) => {
      let offset = content_offset(page)
      let sha = resolve_content_ref(pool, scope, git_dir, revision)
      let commits = match sha {
        Some(commit) =>
          @gitops.content_log(
            git_dir,
            commit,
            offset.to_int64(),
            CONTENT_PAGE_SIZE + 1,
          )
        None => []
      }
      let (items, has_more) = content_page(commits, 0)
      Log({
        sha: Nullable(sha.map(@v1.CommitId::parse)),
        items: items.map(commit => {
          sha: @v1.CommitId::parse(commit.hash),
          subject: commit.subject,
          author: commit.author,
          date: commit.date,
        }),
        has_more,
      })
    }
  }
  require_current_scope(pool, scope)
  authorize_repository(pool, actor, scope.repo, Read)
  result
}

///|
fn content_offset(page : Int64) -> Int32 raise {
  guard page > 0L && page <= @domain.max_page else {
    raise @domain.BadRequest(message="invalid page")
  }
  (page.to_int() - 1) * CONTENT_PAGE_SIZE
}

///|
fn[A] content_page(entries : Array[A], offset : Int32) -> (ArrayView[A], Bool) {
  let start = if offset < entries.length() { offset } else { entries.length() }
  let stop = if start + CONTENT_PAGE_SIZE < entries.length() {
    start + CONTENT_PAGE_SIZE
  } else {
    entries.length()
  }
  (entries[start:stop], stop < entries.length())
}

///|
fn validate_content_path(path : String, root_allowed~ : Bool) -> Unit raise {
  guard (root_allowed && path.is_empty()) ||
    (
      path.length() <= 4096 &&
      !path.contains_char('\u{0}') &&
      @domain.valid_repo_path(path)
    ) else {
    raise @domain.BadRequest(message="invalid repository path")
  }
}

///|
async fn resolve_content_ref(
  pool : @database.Database,
  scope : RepositoryScope,
  git_dir : String,
  revision : String?,
) -> String? {
  if revision is Some(value) {
    guard value.length() <= 1024 &&
      @domain.valid_repo_path(value) &&
      !value
      .iter()
      .any(ch => {
        "~^:?*[ ".contains_char(ch) || ch.to_int() <= 32 || ch.to_int() == 127
      }) &&
      !value.contains("..") &&
      !value.contains("@{") else {
      raise @domain.BadRequest(message="invalid repository ref")
    }
  }
  let sha = @gitops.resolve_content_commit(git_dir, revision)
  if sha is None && revision is Some(value) && @gitops.valid_commit_sha(value) {
    // MR history already exposes these exact commits to repository readers.
    // Scope the lookup to recorded revisions because Git also retains other data.
    let recorded = @repo_db.find_pull_request_commit(pool, scope.id, value)
      is Some(_)
    if recorded {
      return Some(value)
    }
  }
  guard revision is None || sha is Some(_) else {
    raise @domain.NotFound(message="repository revision not found")
  }
  sha
}

///|
// Offline maintenance. Use the same write lock as the comparison and CI
// publishers, and resolve both repository identity and consumers under it.
pub async fn reconcile_pull_archive(
  pool : @database.Database,
  root : String,
  repo : @domain.RepoId,
  apply~ : Bool,
) -> (Int32, Int32) {
  let lock = repository_write_lock(root, repo)
  defer lock.close()
  guard @repo_db.local_id(pool, repo.owner, repo.name) is Some(row) else {
    raise @domain.NotFound(message="repository is not registered or ready")
  }
  let dir = resolve_repository_dir(root, repo)
  let objects = @repo_db.archive_objects(pool, row.id)
  @gitops.reconcile_pull_archive(dir, objects, apply~)
}
