///|
pub async fn create_managed_repository(
  pool : @database.Database,
  root : String,
  repo : @domain.RepoId,
  visibility : String,
  import_existing : Bool,
  archive_imported_refs~ : Bool = false,
) -> Unit {
  guard !archive_imported_refs || import_existing else {
    raise @domain.BadRequest(
      message="--archive-imported-refs requires --import",
    )
  }
  ignore(@domain.parse_repo_name(repo.path()[:]))
  guard visibility == "public" || visibility == "private" else {
    raise @domain.BadRequest(message="visibility must be public or private")
  }
  guard @identity.get_team_by_name_key(pool, repo.owner) is Some(team) else {
    raise @domain.NotFound(
      message="repository owner must be an existing personal or organization team",
    )
  }
  let lock = repository_write_lock(root, repo)
  defer lock.close()
  guard @identity.get_team_by_name_key(pool, repo.owner).map(t => t.id) ==
    Some(team.id) else {
    raise @domain.NotFound(message="repository team no longer matches")
  }
  let exists = @repo_db.find_name(pool, team.id, repo.name)
  guard exists is None else {
    raise @domain.BadRequest(message="repository is already registered")
  }
  pool.with_read_snapshot(client => {
    require_repository_name_available(client, repo)
  })
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let git_dir = repo.git_dir(root)
  if import_existing {
    let _ = resolve_repository_dir(root, repo)
  } else {
    guard !@fs.exists(git_dir) else {
      raise @domain.BadRequest(
        message="repository directory already exists; use --import to register it",
      )
    }
    let owner_dir = "\{root}/\{repo.owner}"
    if !@fs.exists(owner_dir) {
      @fs.mkdir(owner_dir, permission=0o750)
    }
    guard @fs.realpath(owner_dir) == owner_dir else {
      raise @domain.BadRequest(
        message="repository owner directory must not be a symbolic link",
      )
    }
    let output_result = @process.run(
      "git",
      ["init", "--bare", "--initial-branch=main", git_dir],
      stdout=Collect,
      stderr=DuplicateStdout,
    )
    let code = output_result.exit_code
    guard code == 0 else {
      raise @domain.BadRequest(
        message="git init failed: \{output_result.stdout_text()}",
      )
    }
  }
  let bare = @gitops.run_git(git_dir, ["rev-parse", "--is-bare-repository"])
  guard bare.trim() == "true" else {
    raise @domain.BadRequest(message="only bare repositories can be registered")
  }
  if import_existing {
    @gitops.prepare_import_refs(git_dir, archive=archive_imported_refs)
  }
  pool.with_transaction(tx => {
    tx.lock(RepositoryName(repo.path()))
    require_repository_name_available(tx.reader(), repo)
    ignore(@repo_db.register(tx, team.id, repo.name, visibility))
  })
}
