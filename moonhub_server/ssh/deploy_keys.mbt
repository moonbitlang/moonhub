///|
pub type DeployKey = @queries.DeployKey

///|
pub async fn require_deploy_key_manager(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> @repository.RepositoryScope {
  let scope = @repository.repository_scope(pool, actor, repo)
  guard @identity.can_manage_team(pool, actor, scope.team_id) else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
  scope
}

///|
async fn deploy_key_manager_tx(
  tx : @database.DbTransaction,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> @repository.RepositoryScope {
  let scope = @repository.repository_scope_tx(tx, actor, repo)
  guard @identity.can_manage_team_tx(tx, actor, scope.team_id) else {
    raise @domain.Forbidden(message="repository owner or admin required")
  }
  scope
}

///|
pub async fn repository_deploy_keys(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[DeployKey] {
  let scope = require_deploy_key_manager(pool, actor, repo)
  pool.with_client(client => @queries.list_deploy_keys(client, scope.id))
}

///|
pub async fn add_repository_deploy_key(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  title : String,
  key : SshPublicKey,
  write_access~ : Bool = false,
) -> Int64 {
  let title = title.trim().to_owned()
  guard !title.is_empty() && title.length() <= 200 else {
    raise @domain.BadRequest(
      message="key title must contain 1 to 200 characters",
    )
  }
  let key = parse_ssh_public_key(key.public_key)
  pool.with_client(client => {
    client.with_transaction(tx => {
      let scope = deploy_key_manager_tx(tx, actor, repo)
      require_unused_public_key(tx, key)
      let id = @queries.insert_deploy_key(
        tx,
        scope.id,
        title,
        key.public_key,
        key.fingerprint,
        write_access,
        actor.id,
      )
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "deploy_key_added",
        "key=\{id}; fingerprint=\{key.fingerprint}; write_access=\{write_access}",
      )
      id
    })
  })
}

///|
pub async fn set_repository_deploy_key_access(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  key_id : Int64,
  write_access : Bool,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let scope = deploy_key_manager_tx(tx, actor, repo)
      guard @queries.deploy_key_access(tx, key_id, scope.id) is Some(previous) else {
        raise @domain.NotFound(message="active deploy key not found")
      }
      if previous == write_access {
        return
      }
      @queries.update_access(tx, key_id, write_access)
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "deploy_key_access_changed",
        "key=\{key_id}; write_access=\{previous}->\{write_access}",
      )
    })
  })
}

///|
pub async fn revoke_repository_deploy_key(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  key_id : Int64,
) -> Unit {
  pool.with_client(client => {
    client.with_transaction(tx => {
      let scope = deploy_key_manager_tx(tx, actor, repo)
      let changed = @queries.revoke_deploy_key(tx, key_id, scope.id)
      guard changed == 1 else {
        raise @domain.NotFound(message="active deploy key not found")
      }
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "deploy_key_revoked",
        "key=\{key_id}",
      )
    })
  })
}

///|
async fn require_unused_public_key(
  tx : @database.DbTransaction,
  key : SshPublicKey,
) -> Unit {
  guard !@queries.key_exists(tx, key.fingerprint, key.public_key) else {
    raise @domain.BadRequest(
      message="this public key is already registered (possibly revoked); use a new key",
    )
  }
}
