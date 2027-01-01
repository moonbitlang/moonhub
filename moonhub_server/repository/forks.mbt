///|
pub fn valid_fork_pr_check_policy(policy : String) -> Bool {
  policy == "disabled" || policy == "approval_required" || policy == "untrusted"
}

///|
pub async fn fork_pr_check_policy(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> String {
  let scope = repository_scope(pool, actor, repo)
  @repo_db.fork_pr_check_policy(pool, scope.id)
}

///|
pub async fn fork_pr_check_policy_by_id(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
) -> String {
  @repo_db.fork_pr_check_policy(pool, repository_id)
}

///|
pub async fn set_fork_pr_check_policy(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  policy : String,
) -> Unit {
  let clean = policy.trim().to_owned()
  guard valid_fork_pr_check_policy(clean) else {
    raise @domain.BadRequest(
      message="fork PR check policy must be disabled, approval_required, or untrusted",
    )
  }
  let scope = repository_scope(pool, actor, repo)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
  with_repository_write(pool, root, actor, scope, (scope, _) => {
    guard @identity.can_manage_team(pool, actor, scope.team_id) else {
      raise @domain.Forbidden(message="repository owner or admin required")
    }
    pool.with_transaction(tx => {
      ignore(@repo_db.set_fork_pr_check_policy(tx, clean, scope.id))
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "fork_pr_check_policy",
        clean,
      )
    })
  })
}

///|
pub async fn fork_source_repository_id(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
) -> @domain.RepositoryId? {
  @repo_db.fork_source_repository_id(pool, repository_id)
}

///|
pub async fn repository_repo_id(
  pool : @database.Database,
  repository_id : @domain.RepositoryId,
) -> @domain.RepoId? {
  @repo_db.repository_repo_id(pool, repository_id)
}

///|
pub async fn fork_repository(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  source_repo : @domain.RepoId,
  target_owner : String,
  target_name : String,
) -> RepositoryScope {
  let target_repo : @domain.RepoId = {
    owner: target_owner.trim().to_owned(),
    name: target_name.trim().to_owned(),
  }
  ignore(@domain.parse_repo_name(target_repo.path()[:]))
  let source_scope = readable_repository_scope(pool, Some(actor), source_repo)
  guard @identity.get_team_by_name_key(pool, target_repo.owner) is Some(team) else {
    raise @domain.NotFound(message="target namespace not found")
  }
  guard @identity.can_manage_team(pool, actor, team.id) else {
    raise @domain.Forbidden(
      message="owner or admin permission required in target namespace",
    )
  }
  guard !(source_scope.repo.owner == target_repo.owner &&
    source_scope.repo.name == target_repo.name) else {
    raise @domain.BadRequest(message="cannot fork a repository onto itself")
  }
  let source_access = @repo_db.access(
    pool,
    actor.id,
    source_repo.owner,
    source_repo.name,
  )
  let visibility = match source_access {
    Some(row) => row.visibility
    None => "private"
  }
  let (source_lock, source_dir) = open_repository_read(
    pool,
    root,
    Some(actor),
    source_scope,
  )
  defer source_lock.close()
  let target_lock = repository_write_lock(root, target_repo)
  defer target_lock.close()
  let root_real = @domain.trim_trailing_slash(@fs.realpath(root))
  let target_dir = target_repo.git_dir(root_real)
  guard !@fs.exists(target_dir) else {
    raise @domain.BadRequest(message="target repository already exists")
  }
  let owner_dir = "\{root_real}/\{target_repo.owner}"
  if !@fs.exists(owner_dir) {
    @fs.mkdir(owner_dir, permission=0o750)
  }
  guard @fs.realpath(owner_dir) == owner_dir else {
    raise @domain.BadRequest(
      message="repository owner directory must not be a symbolic link",
    )
  }
  let (code, output) = @process.collect_output_merged("git", [
    "clone", "--bare", "--no-hardlinks", "--quiet", source_dir, target_dir,
  ])
  guard code == 0 else {
    raise @domain.BadRequest(message="git fork clone failed: \{output.text()}")
  }
  let default_branch = @gitops.run_git(target_dir, [
    "symbolic-ref", "--short", "HEAD",
  ]) catch {
    _ => "main"
  }
  let clean_branch = if default_branch.trim().is_empty() {
    "main"
  } else {
    default_branch.trim().to_owned()
  }
  let created_id = pool.with_transaction(tx => {
    tx.lock(RepositoryName(target_repo.path()))
    require_repository_name_available(tx.reader(), target_repo)
    guard @repo_db.insert_fork_repository(
        tx,
        team.id,
        target_repo.name,
        visibility,
        clean_branch,
        source_scope.id,
      )
      is Some(id) else {
      raise @domain.BadRequest(message="repository already exists")
    }
    @repo_db.record_audit(
      tx,
      id,
      actor.id,
      "repository_forked",
      source_scope.repo.path(),
    )
    id
  })
  { id: created_id, team_id: team.id, repo: target_repo, }
}
