///|
pub struct RepositorySettings {
  scope : RepositoryScope
  visibility : String
}

///|
pub async fn repository_settings(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> RepositorySettings {
  authorized_settings(
    @repo_db.access(pool, actor.id, repo.owner, repo.name),
    repo,
  )
}

///|
fn authorized_settings(
  row : @repo_db.Access?,
  repo : @domain.RepoId,
) -> RepositorySettings raise {
  guard row is Some(row) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  let admin : Bool = row.is_site_admin
  let role : String? = row.role
  let visibility : String = row.visibility
  guard admin ||
    role is Some(_) ||
    row.collaborator_role is Some(_) ||
    visibility == "public" else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  guard admin || role is Some("owner" | "admin") else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
  { scope: { id: row.id, team_id: row.team_id, repo, }, visibility, }
}

///|
fn check_settings_identity(
  settings : RepositorySettings,
  id : Int64,
) -> Unit raise {
  guard settings.scope.id.0 == id else {
    raise @domain.BadRequest(
      message="repository has changed; reload its settings",
    )
  }
}

///|
pub async fn change_repository_visibility(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
  previous : String,
  target : String,
) -> Unit {
  let initial = repository_settings(pool, actor, repo)
  check_settings_identity(initial, id)
  let expected = initial.scope
  guard (previous == "private" && target == "public") ||
    (previous == "public" && target == "private") else {
    raise @domain.BadRequest(message="invalid visibility change")
  }
  let lock = repository_write_lock(root, repo)
  defer lock.close()
  pool.with_transaction(tx => {
    let current = authorized_settings(
      @repo_db.access_tx(tx, actor.id, repo.owner, repo.name, exclusive=true),
      repo,
    )
    check_settings_identity(current, id)
    require_current_scope_tx(tx, expected)
    guard current.visibility == previous else {
      raise @domain.BadRequest(
        message="visibility has changed; review a new confirmation",
      )
    }
    ignore(@repo_db.set_visibility(tx, target, id))
  })
}

///|
pub async fn set_repository_visibility(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  target : @v1.RepositoryVisibility,
  addresses : SshAddressConfig,
  write_token~ : String,
  https_origin? : String,
) -> @v1.RepositoryResponse {
  let expected = repository_settings(pool, actor, repo).scope
  let target = target.to_string()
  {
    let lock = repository_write_lock(root, repo)
    defer lock.close()
    pool.with_transaction(tx => {
      let live = @identity.authenticate_access_token_tx(
        tx, write_token, "write",
      )
      guard live.id == actor.id else {
        raise @domain.Forbidden(message="repository owner or admin required")
      }
      let current = authorized_settings(
        @repo_db.access_tx(tx, live.id, repo.owner, repo.name, exclusive=true),
        repo,
      )
      check_settings_identity(current, expected.id.0)
      require_current_scope_tx(tx, expected)
      if current.visibility != target {
        ignore(@repo_db.set_visibility(tx, target, expected.id.0))
      }
    })
  }
  repository_details(
    pool,
    root,
    actor,
    repo,
    addresses,
    expected_id=expected.id,
    https_origin?,
  )
}

///|
async fn require_repository_idle(
  client : @database.DbReadSnapshot,
  id : Int64,
) -> Unit {
  guard @repo_db.active_run(client, id) is None else {
    raise @domain.BadRequest(
      message="Actions are unfinished. Cancel them or wait for completion, then retry.",
    )
  }
  guard @repo_db.syncing_mirror(client, id) is None else {
    raise @domain.BadRequest(
      message="A mirror is syncing. Wait for it to finish, then retry.",
    )
  }
  guard @repo_db.sending_webhook(client, id) is None else {
    raise @domain.BadRequest(
      message="A webhook is being sent. Wait for delivery to finish, then retry.",
    )
  }
  guard @repo_db.sending_email(client, id) is None else {
    raise @domain.BadRequest(
      message="A collaboration email is being sent. Wait for delivery to finish, then retry.",
    )
  }
}

///|
pub async fn delete_repository(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
  confirmation : String,
) -> Unit {
  let initial = repository_settings(pool, actor, repo)
  check_settings_identity(initial, id)
  let expected = initial.scope
  guard confirmation == repo.path() else {
    raise @domain.BadRequest(
      message="Enter the full repository name exactly: \{repo.path()}",
    )
  }
  pool.with_read_snapshot(client => require_repository_idle(client, id))
  let lock = repository_write_lock(root, repo)
  defer lock.close()
  pool.with_transaction(tx => {
    check_settings_identity(
      authorized_settings(
        @repo_db.access_tx(tx, actor.id, repo.owner, repo.name, exclusive=true),
        repo,
      ),
      id,
    )
    require_current_scope_tx(tx, expected)
    // The write reservation also serializes worker claims with this check.
    require_repository_idle(tx.reader(), id)
    ignore(
      @repo_db.queue_git_cleanup(
        tx,
        id,
        repo.owner,
        repo.name,
        "\{repo.path()}.git",
      ),
    )
    ignore(@repo_db.queue_mirror_cleanup(tx, repo.owner, repo.name, id))
    // Cascades journal Actions/Cache/Release bytes; the deploy-key trigger revokes keys.
    ignore(@repo_db.delete_repository(tx, id))
  })
}

///|
async fn require_repository_name_available(
  client : @database.DbReadSnapshot,
  repo : @domain.RepoId,
) -> Unit {
  guard @repo_db.pending_cleanup(client, repo.owner, repo.name) is None else {
    raise @domain.BadRequest(
      message="repository files are still being deleted; retry later",
    )
  }
  guard @repo_db.incoming_transfer(client, repo.owner, repo.name) is None else {
    raise @domain.BadRequest(
      message="repository name is reserved by an unfinished transfer; retry later",
    )
  }
}
