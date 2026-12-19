///|
priv struct MirrorKeyPair {
  private_key : String
  public_key : String
}

///|
async fn generate_mirror_key(root : String) -> MirrorKeyPair {
  let work = mirror_work_root(root)
  let directory = work + "/key-" + @identity.random_hex(16)
  @fs.mkdir(directory, permission=0o700)
  defer @fs.rmdir(directory, recursive=true)
  let identity = directory + "/id_ed25519"
  @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let process = @process.spawn(
        group,
        "/usr/bin/ssh-keygen",
        [
          "-q", "-t", "ed25519", "-N", "", "-C", "moonhub-mirror", "-f", identity,
        ],
        inherit_env=false,
        extra_env={ "PATH": "/usr/bin:/bin", "HOME": directory },
        stdin=@process.redirect_from_file("/dev/null"),
        stdout=@process.redirect_to_file("/dev/null"),
        stderr=@process.redirect_to_file("/dev/null"),
      )
      guard process.wait() == 0 else {
        raise @domain.BadRequest(
          message="Could not generate mirror SSH key; try again or contact an administrator",
        )
      }
    })
  })
  {
    private_key: @fs.read_file(identity).text(),
    public_key: @fs.read_file(identity + ".pub").text().trim().to_owned(),
  }
}

///|
pub async fn rotate_mirror_key(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  id : Int64,
  version : Int64,
) -> Unit {
  let scope = require_mirror_manager(pool, actor, repo)
  let lock = mirror_lock(root, id)
  defer lock.close()
  let repository_lock = repository_write_lock(root, scope.repo)
  defer repository_lock.close()
  require_current_scope(pool, scope)
  ignore(require_mirror_manager(pool, mirror_actor(pool, actor.id), repo))
  guard pool.with_client(client => {
    @repo_db.mirror_version(client, id, scope.id, version) is Some(_)
  }) else {
    raise @domain.BadRequest(
      message="mirror changed or was removed; reload before rotating its key",
    )
  }
  let key = generate_mirror_key(root)
  ignore(require_mirror_manager(pool, mirror_actor(pool, actor.id), repo))
  pool.with_client(client => {
    client.with_transaction(tx => {
      guard @repo_db.rotate_mirror_key(tx, actor.id, id, scope.id, version)
        is Some(_) else {
        raise @domain.BadRequest(
          message="mirror changed or was removed; reload before rotating its key",
        )
      }
      ignore(@repo_db.insert_key(tx, id, key.private_key, key.public_key))
      @repo_db.record_audit(
        tx,
        scope.id,
        actor.id,
        "push_mirror_key_rotated",
        id.to_string(),
      )
    })
  })
}
