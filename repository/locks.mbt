///|
// Control files outlive repository and mirror data. Never unlink these locks:
// waiters in other processes must keep referring to the same inode.
async fn control_lock_path(
  root : String,
  category : String,
  key : String,
) -> String {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  for directory in ["\{root}/.locks", "\{root}/.locks/\{category}"] {
    @fs.mkdir(directory, permission=0o700) catch {
      err => if !@fs.exists(directory) { raise err }
    }
    guard @fs.kind(directory, follow_symlink=false) is Directory &&
      @fs.realpath(directory) == directory else {
      raise @domain.BadRequest(message="invalid repository control directory")
    }
  }
  "\{root}/.locks/\{category}/\{key}.lock"
}

///|
pub async fn repository_write_lock(
  root : String,
  repo : @domain.RepoId,
) -> @filelock.FileLock {
  @gitops.file_lock(repository_lock_path(root, repo))
}

///|
pub async fn repository_read_lock(
  root : String,
  repo : @domain.RepoId,
) -> @filelock.FileLock {
  @gitops.file_lock(repository_lock_path(root, repo), mode=Shared)
}

///|
async fn repository_lock_path(root : String, repo : @domain.RepoId) -> String {
  let repo = @domain.parse_transport_repo("\{repo.path()}.git")
  let key = @crypto.bytes_to_hex_string(
    @crypto.sha256(@utf8.encode(repo.path())),
  )
  control_lock_path(root, "repositories", key)
}

///|
// Physical removal and transfer require this lock exclusively.
pub async fn repository_reader_lock(
  root : String,
  repository_id : Int64,
) -> @filelock.FileLock {
  @gitops.file_lock(
    repository_reader_lock_path(root, repository_id),
    mode=Shared,
  )
}

///|
async fn repository_reader_lock_path(root : String, id : Int64) -> String {
  guard id > 0L else {
    raise @domain.BadRequest(message="invalid repository identity")
  }
  control_lock_path(root, "repository-readers", id.to_string())
}

///|
async fn mirror_lock(root : String, id : Int64) -> @filelock.FileLock {
  @gitops.file_lock(mirror_lock_path(root, id))
}

///|
async fn mirror_lock_path(root : String, id : Int64) -> String {
  guard id >= 0L else {
    raise @domain.BadRequest(message="invalid mirror identity")
  }
  control_lock_path(root, "mirrors", id.to_string())
}

///|
pub async fn try_repository_write_lock(
  root : String,
  repo : @domain.RepoId,
) -> @filelock.FileLock? {
  @gitops.try_file_lock(repository_lock_path(root, repo))
}

///|
pub async fn try_repository_work_lock(
  root : String,
  repository_id : Int64,
) -> @filelock.FileLock? {
  guard repository_id > 0L else {
    raise @domain.BadRequest(message="invalid repository identity")
  }
  let path = control_lock_path(
    root,
    "repository-work",
    repository_id.to_string(),
  )
  @gitops.try_file_lock(path)
}

///|
pub async fn try_repository_reader_lock(
  root : String,
  repository_id : Int64,
) -> @filelock.FileLock? {
  @gitops.try_file_lock(
    repository_reader_lock_path(root, repository_id),
    mode=Shared,
  )
}
