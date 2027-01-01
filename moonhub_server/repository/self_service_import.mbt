///|
pub(all) struct NamespaceTrustedHost {
  id : Int64
  host : String
  port : Int64
  fingerprints : Array[String]
  confirmed_at : String
}

///|
pub(all) struct NamespacePendingHostCheck {
  source_url : String
  host : String
  port : Int64
  challenge : String
  fingerprints : Array[String]
  created_at : String
}

///|
/// Public view of a namespace's self-service SSH import configuration.
/// Never exposes the private key.
pub(all) struct NamespaceSshImportStatus {
  configured : Bool
  enabled : Bool
  public_key : String?
  key_version : Int64
  updated_at : String?
  trusted_hosts : Array[NamespaceTrustedHost]
  pending_check : NamespacePendingHostCheck?
  deployment_managed : Bool
}

///|
async fn generate_import_key(root : String) -> MirrorKeyPair {
  let work = mirror_work_root(root)
  let directory = work + "/import-key-" + @identity.random_hex(16)
  @fs.mkdir(directory, permission=0o700)
  defer @fs.rmdir(directory, recursive=true)
  let identity = directory + "/id_ed25519"
  @async.with_timeout(10000, () => {
    @async.with_task_group(group => {
      let process = @process.spawn(
        group,
        "/usr/bin/ssh-keygen",
        [
          "-q", "-t", "ed25519", "-N", "", "-C", "moonhub-import", "-f", identity,
        ],
        inherit_env=false,
        extra_env={ "PATH": "/usr/bin:/bin", "HOME": directory },
        stdin=@process.redirect_from_file("/dev/null"),
        stdout=@process.redirect_to_file("/dev/null"),
        stderr=@process.redirect_to_file("/dev/null"),
      )
      guard process.wait() == 0 else {
        raise @domain.BadRequest(
          message="Could not generate SSH import key; try again or contact an administrator",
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
async fn has_deployment_import_credentials(
  config : RepoImportConfig?,
  owner : String,
) -> Bool {
  guard config is Some(config) else { return false }
  try {
    ignore(team_import_credentials(config, owner))
    true
  } catch {
    _ => false
  }
}

///|
pub async fn namespace_ssh_import_available(
  pool : @database.Database,
  config : RepoImportConfig?,
  team : @identity.TeamSummary,
) -> Bool {
  if @repo_db.load_namespace_ssh_import_config(pool, team.id) is Some(row) &&
    row.enabled &&
    !@repo_db.list_namespace_ssh_import_hosts(pool, team.id).is_empty() {
    return true
  }
  has_deployment_import_credentials(config, team.name_key)
}

///|
pub async fn authorize_namespace_import_source(
  pool : @database.Database,
  config : RepoImportConfig?,
  team : @identity.TeamSummary,
  source : SshImportSource,
) -> Unit {
  if @repo_db.load_namespace_ssh_import_config(pool, team.id) is Some(row) &&
    row.enabled {
    if @repo_db.find_namespace_ssh_import_host(
        pool,
        team.id,
        source.host.to_lower(),
        source.port.to_int().to_int64(),
      )
      is Some(_) {
      return
    }
  }
  if config is Some(config) {
    let deployment_ok = try {
      let creds = team_import_credentials(config, team.name_key)
      authorize_import_source(creds, source)
      true
    } catch {
      _ => false
    }
    if deployment_ok {
      return
    }
  }
  raise @domain.BadRequest(
    message="SSH source host \{source.host}:\{source.port} is not trusted for this namespace; scan and confirm its host key in SSH import setup first",
  )
}

///|
pub async fn namespace_ssh_import_status(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  config : RepoImportConfig?,
) -> NamespaceSshImportStatus {
  require_repository_manager(pool, actor, team)
  let cfg = @repo_db.load_namespace_ssh_import_config(pool, team.id)
  let hosts = @repo_db.list_namespace_ssh_import_hosts(pool, team.id)
  let trusted_hosts : Array[NamespaceTrustedHost] = []
  for row in hosts {
    trusted_hosts.push({
      id: row.id,
      host: row.host,
      port: row.port,
      fingerprints: mirror_host_fingerprints(row.host_keys),
      confirmed_at: row.confirmed_at,
    })
  }
  let pending_check = match
    @repo_db.load_namespace_ssh_import_host_check(pool, team.id) {
    Some(row) =>
      Some(NamespacePendingHostCheck::{
        source_url: row.source_url,
        host: row.host,
        port: row.port,
        challenge: row.challenge,
        fingerprints: mirror_host_fingerprints(row.host_keys),
        created_at: row.created_at,
      })
    None => None
  }
  let deployment_managed = has_deployment_import_credentials(
    config,
    team.name_key,
  )
  match cfg {
    Some(row) =>
      {
        configured: true,
        enabled: row.enabled,
        public_key: Some(row.public_key),
        key_version: row.key_version,
        updated_at: Some(row.updated_at),
        trusted_hosts,
        pending_check,
        deployment_managed,
      }
    None =>
      {
        configured: false,
        enabled: false,
        public_key: None,
        key_version: 0L,
        updated_at: None,
        trusted_hosts,
        pending_check,
        deployment_managed,
      }
  }
}

///|
pub async fn initialize_namespace_ssh_import(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> Unit {
  require_repository_manager(pool, actor, team)
  if @repo_db.load_namespace_ssh_import_config(pool, team.id) is Some(_) {
    pool.with_transaction(tx => {
      ignore(
        @repo_db.set_namespace_ssh_import_enabled(tx, team.id, true, actor.id),
      )
    })
    return
  }
  let key = generate_import_key(root)
  require_repository_manager(pool, actor, team)
  pool.with_transaction(tx => {
    ignore(
      @repo_db.upsert_namespace_ssh_import_key(
        tx,
        team.id,
        key.private_key,
        key.public_key,
        actor.id,
      ),
    )
  })
}

///|
pub async fn rotate_namespace_ssh_import_key(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> Unit {
  require_repository_manager(pool, actor, team)
  let key = generate_import_key(root)
  require_repository_manager(pool, actor, team)
  pool.with_transaction(tx => {
    ignore(
      @repo_db.upsert_namespace_ssh_import_key(
        tx,
        team.id,
        key.private_key,
        key.public_key,
        actor.id,
      ),
    )
  })
}

///|
pub async fn set_namespace_ssh_import_enabled(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  enabled : Bool,
) -> Unit {
  require_repository_manager(pool, actor, team)
  pool.with_transaction(tx => {
    guard @repo_db.set_namespace_ssh_import_enabled(
        tx,
        team.id,
        enabled,
        actor.id,
      ) ==
      1 else {
      raise @domain.BadRequest(
        message="Initialize an SSH import identity before changing its status",
      )
    }
  })
}

///|
pub async fn scan_namespace_ssh_import_host(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  source_url : String,
  mirror_config : MirrorConfig,
) -> NamespacePendingHostCheck {
  require_repository_manager(pool, actor, team)
  let source = parse_ssh_import_source(source_url.trim().to_owned())
  let keys = scan_mirror_host(mirror_config, source)
  let challenge = @identity.random_hex(24)
  require_repository_manager(pool, actor, team)
  pool.with_transaction(tx => {
    @repo_db.save_namespace_ssh_import_host_check(
      tx,
      team.id,
      source.url,
      source.host.to_lower(),
      source.port.to_int().to_int64(),
      challenge,
      keys,
    )
  })
  {
    source_url: source.url,
    host: source.host.to_lower(),
    port: source.port.to_int().to_int64(),
    challenge,
    fingerprints: mirror_host_fingerprints(keys),
    created_at: "",
  }
}

///|
pub async fn confirm_namespace_ssh_import_host(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  challenge : String,
) -> Int64 {
  require_repository_manager(pool, actor, team)
  let trimmed = challenge.trim().to_owned()
  guard !trimmed.is_empty() else {
    raise @domain.BadRequest(message="missing host confirmation challenge")
  }
  pool.with_transaction(tx => {
    guard @repo_db.consume_namespace_ssh_import_host_check(tx, team.id, trimmed)
      is Some(row) else {
      raise @domain.BadRequest(
        message="Host confirmation expired or not found; scan the source host again",
      )
    }
    @repo_db.upsert_namespace_ssh_import_host(
      tx,
      team.id,
      row.host,
      row.port,
      row.host_keys,
      actor.id,
    )
  })
}

///|
pub async fn revoke_namespace_ssh_import_host(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  host_id : Int64,
) -> Unit {
  require_repository_manager(pool, actor, team)
  pool.with_transaction(tx => {
    guard @repo_db.delete_namespace_ssh_import_host(tx, team.id, host_id) == 1 else {
      raise @domain.NotFound(message="trusted SSH import host not found")
    }
  })
}

///|
priv enum WorkerImportTransport {
  SelfService(
    private_key~ : String,
    known_hosts~ : String,
    connect_host~ : String,
  )
  DeploymentManaged(TeamImportCredentials)
}

///|
async fn resolve_worker_import_transport(
  pool : @database.Database,
  config : RepoImportConfig?,
  mirror_config : MirrorConfig,
  team_id : Int64,
  owner : String,
  source : SshImportSource,
) -> WorkerImportTransport {
  if @repo_db.load_namespace_ssh_import_private_key(pool, team_id)
    is Some(private_key) {
    if @repo_db.find_namespace_ssh_import_host(
        pool,
        team_id,
        source.host.to_lower(),
        source.port.to_int().to_int64(),
      )
      is Some(trusted) {
      let connect_host = resolve_mirror_host(mirror_config, source) catch {
        BlockedMirrorHost(message) => raise @domain.BadRequest(message~)
        err => raise err
      }
      let known_hosts = mirror_known_hosts(source, trusted.host_keys)
      return SelfService(private_key~, known_hosts~, connect_host~)
    }
  }
  guard config is Some(config) else {
    raise @domain.BadRequest(
      message="SSH source host \{source.host}:\{source.port} is not configured or trusted for this namespace",
    )
  }
  let credentials = team_import_credentials(config, owner)
  authorize_import_source(credentials, source)
  DeploymentManaged(credentials)
}

///|
/// Verify connectivity and read access to a source repository using the
/// namespace's self-service SSH import identity and confirmed host keys.
pub async fn check_namespace_ssh_import_access(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
  source_url : String,
  mirror_config : MirrorConfig,
) -> Int32 {
  require_repository_manager(pool, actor, team)
  let source = parse_ssh_import_source(source_url.trim().to_owned())
  guard @repo_db.load_namespace_ssh_import_private_key(pool, team.id)
    is Some(private_key) else {
    raise @domain.BadRequest(
      message="Initialize and enable the namespace SSH import identity first",
    )
  }
  guard @repo_db.find_namespace_ssh_import_host(
      pool,
      team.id,
      source.host.to_lower(),
      source.port.to_int().to_int64(),
    )
    is Some(trusted) else {
    raise @domain.BadRequest(
      message="Scan and confirm the host key for \{source.host}:\{source.port} before checking access",
    )
  }
  let connect_host = resolve_mirror_host(mirror_config, source) catch {
    BlockedMirrorHost(message) => raise @domain.BadRequest(message~)
    err => raise err
  }
  let known_hosts = mirror_known_hosts(source, trusted.host_keys)
  let work = mirror_work_root(root)
  let scratch = work + "/import-check-" + @identity.random_hex(16)
  @fs.mkdir(scratch, permission=0o700)
  defer @fs.rmdir(scratch, recursive=true)
  let identity = scratch + "/import_identity"
  @fs.write_file(
    identity,
    private_key,
    create_mode=@fs.CreateNew,
    permission=0o600,
  )
  let hosts_file = scratch + "/known_hosts"
  @fs.write_file(
    hosts_file,
    known_hosts,
    create_mode=@fs.CreateNew,
    permission=0o600,
  )
  let environment = {
    "PATH": "/usr/bin:/bin",
    "LANG": "C.UTF-8",
    "HOME": scratch,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_TERMINAL_PROMPT": "0",
    "GIT_SSH_COMMAND": mirror_config.ssh_command,
    "GIT_SSH_VARIANT": "ssh",
    "MOONHUB_MIRROR_HOST_ADDR": connect_host,
    "MOONHUB_MIRROR_HOST_ALIAS": source.host,
    "MOONHUB_MIRROR_IDENTITY": identity,
    "MOONHUB_MIRROR_KNOWN_HOSTS": hosts_file,
  }
  let output = @async.with_timeout(
    20000,
    () => {
      let (code, stdout, stderr) = @process.collect_output(
        "git",
        [
          "-c",
          "protocol.allow=never",
          "-c",
          "protocol.ssh.allow=always",
          "-c",
          "core.hooksPath=/dev/null",
          "ls-remote",
          "--heads",
          "--tags",
          "--",
          source.url,
        ],
        inherit_env=false,
        extra_env=environment,
      )
      guard code == 0 else {
        let detail = stderr.text().trim().to_owned()
        let message = if detail.is_empty() {
          "Could not verify read access to the source repository"
        } else {
          "Could not verify read access: " + detail
        }
        raise @domain.BadRequest(message~)
      }
      stdout.text()
    },
    error=@domain.BadRequest(message="SSH connectivity check timed out"),
  )
  let mut refs = 0
  for line in output.split("\n") {
    if !line.trim().is_empty() {
      refs += 1
    }
  }
  refs
}
