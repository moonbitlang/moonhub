///|
pub(all) struct PushMirror {
  id : Int64
  url : String
  branch : String?
  public_key : String
  host_keys : String
  host_check : MirrorHostCheck?
  active : Bool
  force_push : Bool
  prune : Bool
  version : Int64
  status : String
  attempts : Int64
  error : String
  last_success_at : String?
  next_attempt_at : String
}

///|
pub(all) struct MirrorAttempt {
  status : String
  error : String
  started_at : String
  completed_at : String?
}

///|
pub async fn require_mirror_manager(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> RepositoryScope {
  let scope = repository_scope(pool, actor, repo)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
  scope
}

///|
// Body reads, lock acquisition, key generation and scans can all outlive
// the account credential that started an API request.
async fn require_mirror_write_tx(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  scope : RepositoryScope,
  write_token : String?,
) -> Unit {
  if write_token is Some(token) {
    let current = @identity.authenticate_access_token_tx(tx, token, "write")
    guard current.id == actor.id &&
      @identity.can_manage_team_tx(tx, current, scope.team_id) else {
      raise @domain.Forbidden(message="repository owner or admin required")
    }
  }
}

///|
pub async fn push_mirrors(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[PushMirror] {
  let scope = require_mirror_manager(pool, actor, repo)
  pool.with_client(client => {
    @repo_db.list_mirrors(client, scope.id).map(row => {
      id: row.id,
      url: row.url,
      branch: row.branch,
      public_key: row.public_key,
      host_keys: row.host_keys,
      host_check: (row.challenge : String?).map(challenge => {
        challenge,
        fingerprints: mirror_host_fingerprints(row.candidate_keys.unwrap_or("")),
      }),
      active: row.active,
      force_push: row.force_push,
      prune: row.prune,
      version: row.version,
      status: row.status,
      attempts: row.attempts,
      error: row.last_error,
      last_success_at: row.last_success_at,
      next_attempt_at: row.next_attempt_at,
    })
  })
}

///|
pub async fn push_mirror(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
) -> PushMirror {
  let mirrors = push_mirrors(pool, actor, repo)
  guard mirrors.iter().find_first(mirror => mirror.id == id) is Some(mirror) else {
    raise @domain.NotFound(message="mirror not found")
  }
  mirror
}

///|
pub async fn mirror_history(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
) -> Array[MirrorAttempt] {
  let scope = require_mirror_manager(pool, actor, repo)
  pool.with_client(client => {
    @repo_db.mirror_history(client, scope.id, id).map(row => {
      status: row.status,
      error: row.error,
      started_at: row.started_at,
      completed_at: row.completed_at,
    })
  })
}

///|
async fn mirror_work_root(root : String) -> String {
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let work = "\{root}/.mirrors"
  if !@fs.exists(work) {
    @fs.mkdir(work, permission=0o700) catch {
      err => if !@fs.exists(work) { raise err }
    }
  }
  guard @fs.realpath(work) == work &&
    @fs.kind(work, follow_symlink=false) is Directory else {
    raise @domain.BadRequest(message="invalid mirror working directory")
  }
  work
}

///|
async fn mirror_branch_ref(
  git_dir : String,
  branch : String,
  force_push : Bool,
  prune : Bool,
) -> String {
  guard !force_push && !prune else {
    raise @domain.BadRequest(
      message="Disable force updates and remote deletion for single-branch mirrors",
    )
  }
  guard !@gitops.is_merge_queue_branch(branch) &&
    !branch.is_empty() &&
    branch.length() <= 200 &&
    !branch.contains_char('\u{0}') &&
    !branch.has_prefix("-") &&
    !branch.has_prefix("refs/") &&
    branch != "HEAD" else {
    raise @domain.BadRequest(
      message="Enter one valid branch name, such as main",
    )
  }
  let reference = "refs/heads/\{branch}"
  let (code, _) = @gitops.merge_git_command(git_dir, [
    "check-ref-format", reference,
  ])
  guard code == 0 else {
    raise @domain.BadRequest(
      message="Enter one valid branch name, such as main",
    )
  }
  reference
}

///|
pub async fn mirror_refspecs(
  git_dir : String,
  branch : String?,
) -> Array[String] {
  match branch {
    Some(branch) => {
      let reference = mirror_branch_ref(git_dir, branch, false, false)
      [reference + ":" + reference]
    }
    None =>
      [
        "refs/heads/*:refs/heads/*", "refs/tags/*:refs/tags/*", "^refs/heads/gh-readonly-queue",
        "^refs/heads/gh-readonly-queue/*",
      ]
  }
}

///|
pub(all) enum MirrorMutation {
  Create
  Update(Int64, Int64)
}

///|
pub(all) struct MirrorSettings {
  url : String
  active : Bool
  force_push : Bool
  prune : Bool
  branch : String?
}

///|
pub async fn save_push_mirror(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  mutation : MirrorMutation,
  settings : MirrorSettings,
  write_token? : String,
) -> Int64 {
  let scope = require_mirror_manager(pool, actor, repo)
  let { url, active, force_push, prune, branch, } = settings
  let id = match mutation {
    Create => None
    Update(id, _) => Some(id)
  }
  let target = parse_ssh_import_source(url.trim().to_owned())
  // Configuration writes serialize with a claimed transfer. A busy transfer can be retried.
  let lock = if id is Some(id) { Some(mirror_lock(root, id)) } else { None }
  defer (if lock is Some(lock) { lock.close() })
  let repository_lock = repository_write_lock(root, scope.repo)
  defer repository_lock.close()
  require_current_scope(pool, scope)
  ignore(require_mirror_manager(pool, mirror_actor(pool, actor.id), repo))
  if branch is Some(name) {
    ignore(
      mirror_branch_ref(
        resolve_repository_dir(root, repo),
        name,
        force_push,
        prune,
      ),
    )
  }
  let inherited : String = if mutation is Update(id, version) {
    let previous = pool.with_client(client => {
      guard @repo_db.mirror_host(client, id, scope.id, version) is Some(row) else {
        raise @domain.BadRequest(
          message="mirror changed or was removed; reload before saving",
        )
      }
      ((row.url : String), (row.host_keys : String))
    })
    let old = parse_ssh_import_source(previous.0)
    if old.host == target.host && old.port == target.port {
      previous.1
    } else {
      ""
    }
  } else {
    ""
  }
  let host_keys = normalize_mirror_host_keys(inherited)
  if active {
    ignore(mirror_known_hosts(target, host_keys))
  }
  let key = if id is None ||
    !pool.with_client(client => @repo_db.find_key(client, id) is Some(_)) {
    Some(generate_mirror_key(root))
  } else {
    None
  }
  ignore(require_mirror_manager(pool, mirror_actor(pool, actor.id), repo))
  pool.with_client(client => {
    client.with_transaction(tx => {
      require_mirror_write_tx(tx, actor, scope, write_token)
      guard @repo_db.duplicate_destination(tx, scope.id, target.url, id) is None else {
        raise @domain.BadRequest(
          message="this mirror destination already exists",
        )
      }
      let saved = match mutation {
        Create => {
          guard @repo_db.mirror_ids(tx, scope.id).length() < 5 else {
            raise @domain.BadRequest(
              message="a repository supports up to five push mirrors",
            )
          }
          @repo_db.create_mirror(
            tx,
            scope.id,
            actor.id,
            target.url,
            branch.unwrap_or(""),
            active,
            force_push,
            prune,
            if active {
              "pending"
            } else {
              "disabled"
            },
            host_keys,
          )
        }
        Update(id, version) => {
          guard @repo_db.update_mirror(
              tx,
              actor.id,
              target.url,
              branch.unwrap_or(""),
              host_keys,
              active,
              force_push,
              prune,
              if active {
                "pending"
              } else {
                "disabled"
              },
              id,
              scope.id,
              version,
            )
            is Some(row) else {
            raise @domain.BadRequest(
              message="mirror changed or was removed; reload before saving",
            )
          }
          (row.id : Int64)
        }
      }
      ignore(@repo_db.clear_host_check(tx, saved))
      if key is Some(key) {
        ignore(@repo_db.insert_key(tx, saved, key.private_key, key.public_key))
      }
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "push_mirror",
        saved.to_string(),
      )
      saved
    })
  })
}

///|
pub async fn push_mirror_action(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
  version : Int64,
  action : String,
  write_token? : String,
) -> Unit {
  let scope = require_mirror_manager(pool, actor, repo)
  let lock = mirror_lock(root, id)
  defer lock.close()
  let repository_lock = repository_write_lock(root, scope.repo)
  defer repository_lock.close()
  require_current_scope(pool, scope)
  ignore(require_mirror_manager(pool, mirror_actor(pool, actor.id), repo))
  pool.with_client(client => {
    client.with_transaction(tx => {
      require_mirror_write_tx(tx, actor, scope, write_token)
      guard @repo_db.mirror_active(tx, id, scope.id, version) is Some(row) else {
        raise @domain.BadRequest(
          message="mirror changed or was removed; reload before continuing",
        )
      }
      if action == "delete" {
        ignore(@repo_db.delete_mirror(tx, id))
      } else {
        guard action == "sync" && (row.active : Bool) else {
          raise @domain.BadRequest(message="enable the mirror before syncing")
        }
        ignore(@repo_db.request_sync(tx, id))
      }
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "push_mirror_action",
        action + ":" + id.to_string(),
      )
    })
  })
}
