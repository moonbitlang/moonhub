///|
pub async fn repository_transfer_targets(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  source_team_id : Int64,
) -> Array[(Int64, String)] {
  @repo_db.transfer_targets(pool, actor.id, source_team_id).map(row => {
    (row.id, row.name_key)
  })
}

///|
async fn require_transfer_namespace(
  client : @database.DbReadSnapshot,
  actor_id : @domain.UserId,
  team_id : Int64,
) -> String {
  guard @repo_db.transfer_name(client, actor_id, team_id) is Some(row) else {
    raise @domain.Forbidden(
      message="namespace owner or admin access is required on both sides of the transfer",
    )
  }
  row.name_key
}

///|
async fn require_transfer_idle(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit {
  require_repository_idle(client, id)
  guard @repo_db.active_merge(client, id) is None else {
    raise @domain.BadRequest(
      message="A merge is queued or running. Wait for it to finish, then retry.",
    )
  }
}

///|
fn transfer_lock_order(
  source : @domain.RepoId,
  target : @domain.RepoId,
) -> (@domain.RepoId, @domain.RepoId) {
  if source.owner < target.owner {
    (source, target)
  } else {
    (target, source)
  }
}

///|
async fn transfer_path_present(path : String) -> Bool {
  try @fs.kind(path, follow_symlink=false) catch {
    @os_error.OSError(_) as err if err.is_ENOENT() => false
    err => raise err
  } noraise {
    _ => true
  }
}

///|
async fn sync_transfer_directory(path : String) -> Unit {
  let directory = @fs.open(path, mode=ReadOnly)
  defer directory.close()
  directory.sync()
}

///|
async fn move_repository_directory(
  root : String,
  from : @domain.RepoId,
  to : @domain.RepoId,
) -> Unit {
  let path = resolve_repository_dir(root, from)
  let parent = "\{root}/\{to.owner}"
  guard @fs.kind(parent, follow_symlink=false) is Directory &&
    @fs.realpath(parent) == parent else {
    raise @domain.BadRequest(message="invalid repository owner directory")
  }
  // Do not commit repository ownership until the rename is durable on disk.
  @fs.rename(path, to.git_dir(root), replace=false)
  sync_transfer_directory(parent)
  sync_transfer_directory("\{root}/\{from.owner}")
}

///|
// The journal and ready flag are committed together. The original team_id
// remains authoritative until the durable move and final transaction succeed.
pub async fn transfer_repository(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
  target_team_id : Int64,
  confirmation : String,
) -> @domain.RepoId {
  let settings = repository_settings(pool, actor, repo)
  check_settings_identity(settings, id)
  let scope = settings.scope
  guard confirmation == repo.path() else {
    raise @domain.BadRequest(
      message="Enter the full repository name exactly: \{repo.path()}",
    )
  }
  guard target_team_id != scope.team_id else {
    raise @domain.BadRequest(message="Choose a different namespace")
  }
  let owner = pool.with_read_snapshot(reader => {
    require_transfer_namespace(reader, actor.id, target_team_id)
  })
  let target = @domain.parse_transport_repo("\{owner}/\{repo.name}.git")
  let root = @domain.trim_trailing_slash(@fs.realpath(root))
  let (first, second) = transfer_lock_order(repo, target)
  let first_lock = repository_write_lock(root, first)
  defer first_lock.close()
  let second_lock = repository_write_lock(root, second)
  defer second_lock.close()
  guard @gitops.try_file_lock(
      repository_reader_lock_path(root, @domain.RepositoryId::new(id)),
    )
    is Some(readers) else {
    raise @domain.BadRequest(
      message="A Git read is in progress. Wait for it to finish, then retry.",
    )
  }
  defer readers.close()
  require_current_scope(pool, scope)
  ignore(repository_settings(pool, actor, repo))
  let git_dir = resolve_repository_dir(root, repo)
  recover_ref_events_locked(pool, scope, git_dir)
  let parent = "\{root}/\{target.owner}"
  @fs.mkdir(parent, permission=0o750, allow_exist=true)
  guard @fs.kind(parent, follow_symlink=false) is Directory &&
    @fs.realpath(parent) == parent else {
    raise @domain.BadRequest(message="invalid destination namespace directory")
  }
  guard !transfer_path_present(target.git_dir(root)) else {
    raise @domain.BadRequest(
      message="Destination repository directory already exists",
    )
  }
  sync_transfer_directory(root)
  @async.protect_from_cancel(() => {
    pool.with_transaction(tx => {
      tx.lock_all(exclusive=[
        RepositoryName(scope.repo.path()),
        RepositoryName(target.path()),
      ])
      require_current_scope_tx(tx, scope)
      ignore(
        authorized_settings(
          @repo_db.access_tx(
            tx,
            actor.id,
            repo.owner,
            repo.name,
            exclusive=true,
          ),
          repo,
        ),
      )
      guard require_transfer_namespace(tx.reader(), actor.id, target_team_id) ==
        target.owner else {
        raise @domain.BadRequest(message="Destination namespace has changed")
      }
      require_repository_name_available(tx.reader(), target)
      guard @repo_db.transfer_conflict(tx, target_team_id, target.name) is None else {
        raise @domain.BadRequest(
          message="Destination repository name is already taken",
        )
      }
      require_transfer_idle(tx.reader(), id)
      ignore(@repo_db.begin_transfer(tx, id, target_team_id, repo.name))
      ignore(@repo_db.hide_repository(tx, id))
    })
    errdefer (@async.protect_from_cancel(() => {
      rollback_repository_transfer(pool, root, scope, target, target_team_id)
    }) catch {
      err => println("repository transfer recovery for \{id} failed: \{err}")
    })
    move_repository_directory(root, repo, target)
    pool.with_transaction(tx => {
      tx.lock_all(exclusive=[
        RepositoryName(scope.repo.path()),
        RepositoryName(target.path()),
      ])
      guard require_transfer_namespace(tx.reader(), actor.id, scope.team_id) ==
        repo.owner &&
        require_transfer_namespace(tx.reader(), actor.id, target_team_id) ==
        target.owner else {
        raise @domain.BadRequest(
          message="A namespace has changed during transfer",
        )
      }
      require_transfer_idle(tx.reader(), id)
      let changed = @repo_db.finish_transfer(
        tx,
        target_team_id,
        id,
        scope.team_id,
        repo.name,
      )
      guard changed == 1 else {
        raise @domain.BadRequest(
          message="Repository has changed during transfer",
        )
      }
      let cleared = @repo_db.clear_collaborators(tx, scope.id)
      retarget_attachment_links(tx, @domain.RepositoryId::new(id), repo, target)
      ignore(@repo_db.retarget_email(tx, repo.path(), target.path(), id))
      if cleared > 0 {
        @repo_db.record_audit(
          tx,
          scope.id,
          actor.id,
          "collaborators_cleared",
          "cleared \{cleared} collaborator(s) during transfer \{repo.path()} -> \{target.path()}",
        )
      }
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "repository_transferred",
        "\{repo.path()} -> \{target.path()}",
      )
      ignore(@repo_db.remove_transfer(tx, id))
    })
    target
  })
}

///|
async fn rollback_repository_transfer(
  pool : @database.Database,
  root : String,
  scope : RepositoryScope,
  target : @domain.RepoId,
  target_team_id : Int64,
) -> Unit {
  // Recheck after taking both names' locks: another process could have completed
  // the transfer or recovery since this worker selected the journal row.
  guard @repo_db.pending_transfer(
      pool,
      scope.id,
      scope.team_id,
      scope.repo.name,
      target_team_id,
      scope.repo.owner,
      target.owner,
    )
    is Some(_) else {
    return
  }
  let source_exists = transfer_path_present(scope.repo.git_dir(root))
  let target_exists = transfer_path_present(target.git_dir(root))
  guard source_exists != target_exists else {
    raise @domain.BadRequest(
      message="ambiguous repository transfer paths; operator inspection required",
    )
  }
  if target_exists {
    move_repository_directory(root, target, scope.repo)
  } else {
    ignore(resolve_repository_dir(root, scope.repo))
    // A prior rollback may have renamed the directory but failed to sync it.
    sync_transfer_directory("\{root}/\{scope.repo.owner}")
    sync_transfer_directory("\{root}/\{target.owner}")
  }
  pool.with_transaction(tx => {
    tx.lock_all(exclusive=[
      RepositoryName(scope.repo.path()),
      RepositoryName(target.path()),
    ])
    ignore(@repo_db.restore_repository(tx, scope.id))
    ignore(@repo_db.clear_transfer(tx, scope.id))
  })
}

///|
async fn recover_repository_transfers(
  pool : @database.Database,
  root : String,
  after~ : Int64 = 0L,
) -> Int64 {
  let rows = @repo_db.transfers(pool, after)
  let mut cursor = 0L
  for row in rows {
    let id : Int64 = row.id
    cursor = id
    try {
      let name : String = row.name
      let source : String = row.source
      let target : String = row.target
      guard source != target else {
        raise @domain.BadRequest(message="invalid repository transfer journal")
      }
      let repo = @domain.parse_transport_repo("\{source}/\{name}.git")
      let target = @domain.parse_transport_repo("\{target}/\{name}.git")
      let scope : RepositoryScope = {
        id: @domain.RepositoryId::new(id),
        team_id: row.team_id,
        repo,
      }
      let (first, second) = transfer_lock_order(repo, target)
      guard @gitops.try_file_lock(repository_lock_path(root, first))
        is Some(first_lock) else {
        continue
      }
      defer first_lock.close()
      guard @gitops.try_file_lock(repository_lock_path(root, second))
        is Some(second_lock) else {
        continue
      }
      defer second_lock.close()
      guard @gitops.try_file_lock(
          repository_reader_lock_path(root, @domain.RepositoryId::new(id)),
        )
        is Some(readers) else {
        continue
      }
      defer readers.close()
      let root = @domain.trim_trailing_slash(@fs.realpath(root))
      @async.protect_from_cancel(() => {
        rollback_repository_transfer(
          pool,
          root,
          scope,
          target,
          row.target_team_id,
        )
      })
    } catch {
      err if @async.is_being_cancelled() => raise err
      err => println("repository transfer recovery for \{id} failed: \{err}")
    }
  }
  cursor
}
