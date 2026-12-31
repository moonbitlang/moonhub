///|
pub struct SshPublicKey {
  public_key : String
  fingerprint : String
}

///|
priv enum SshCommandKind {
  GitPack
  LfsAuthenticate
}

///|
priv struct SshRequest {
  kind : SshCommandKind
  repo : @domain.RepoId
  operation : @repository.RepoOperation
}

///|
pub fn parse_ssh_public_key(text : String) -> SshPublicKey raise {
  let text = text.trim().to_owned()
  guard text.length() <= 16384 && !text.contains("\n") && !text.contains("\r") else {
    raise @domain.BadRequest(message="expected one OpenSSH Ed25519 public key")
  }
  let fields = text
    .replace(old="\t", new=" ")
    .split(" ")
    .filter(field => !field.is_empty())
    .collect()
  guard fields.length() >= 2 && fields[0] == "ssh-ed25519" else {
    raise @domain.BadRequest(
      message="only OpenSSH Ed25519 public keys are supported",
    )
  }
  let bytes = @base64.decode(fields[1]) catch {
    _ => raise @domain.BadRequest(message="invalid public key encoding")
  }
  let prefix = b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20"
  guard bytes.length() == 51 else {
    raise @domain.BadRequest(message="invalid Ed25519 public key")
  }
  for i = 0; i < prefix.length(); i = i + 1 {
    guard bytes[i] == prefix[i] else {
      raise @domain.BadRequest(message="invalid Ed25519 public key")
    }
  }
  {
    public_key: "ssh-ed25519 \{@base64.encode(bytes)}",
    fingerprint: "SHA256:\{@base64.encode(Bytes::from_array(@crypto.sha256(bytes)), padding=false)}",
  }
}

///|
fn parse_ssh_request(command : String) -> SshRequest raise {
  guard command.length() <= 1024 &&
    !command.contains("\n") &&
    !command.contains("\r") else {
    raise @domain.BadRequest(message="SSH command too long")
  }
  guard command.split_once(" ") is Some((service, argument)) else {
    raise @domain.BadRequest(
      message="only Git fetch, push, and LFS authenticate commands are allowed",
    )
  }
  if service == "git-lfs-authenticate" {
    let rest = argument.trim().to_owned()
    guard rest.rev_split_once(" ") is Some((raw_repo, raw_op)) else {
      raise @domain.BadRequest(
        message="expected repository path and download or upload operation",
      )
    }
    let operation = match raw_op.trim().to_owned() {
      "download" => @repository.Read
      "upload" => @repository.Write
      _ =>
        raise @domain.BadRequest(
          message="git-lfs-authenticate only accepts download or upload",
        )
    }
    let target = raw_repo.trim().to_owned()
    let repo_arg = if target.has_prefix("'") &&
      target.has_suffix("'") &&
      target.length() > 2 {
      target[1:target.length() - 1].to_owned()
    } else {
      guard !target.contains("'") &&
        !target.contains("\"") &&
        !target.contains(" ") &&
        !target.contains("\t") else {
        raise @domain.BadRequest(message="invalid LFS repository path")
      }
      target
    }
    let repo = @domain.parse_transport_repo(repo_arg)
    return { kind: LfsAuthenticate, repo, operation, }
  }
  let operation = match service {
    "git-upload-pack" => @repository.Read
    "git-receive-pack" => @repository.Write
    _ =>
      raise @domain.BadRequest(
        message="only Git fetch and push commands are allowed",
      )
  }
  let argument = argument.trim()
  guard argument.has_prefix("'") &&
    argument.has_suffix("'") &&
    argument.length() > 2 else {
    raise @domain.BadRequest(message="expected a single quoted repository path")
  }
  let repo = @domain.parse_transport_repo(
    argument[1:argument.length() - 1].to_owned(),
  )
  { kind: GitPack, repo, operation, }
}

///|
fn resolve_lfs_http_origin(
  pool : @database.Database,
  origin_override : String?,
) -> String raise {
  let raw = match origin_override {
    Some(o) if !o.trim().is_empty() => o.trim().to_owned()
    _ =>
      match @env.get_env_var("MOONHUB_GIT_HTTPS_ORIGIN") {
        Some(o) if !o.trim().is_empty() => o.trim().to_owned()
        _ => {
          let _ = pool
          "http://127.0.0.1:8080"
        }
      }
  }
  guard (raw.has_prefix("https://") || raw.has_prefix("http://")) &&
    !raw.contains("?") &&
    !raw.contains("#") else {
    raise @domain.BadRequest(message="invalid Git LFS HTTP origin")
  }
  if raw.has_suffix("/") {
    raw[:raw.length() - 1].to_owned()
  } else {
    raw
  }
}

///|
/// Authorize an SSH `git-lfs-authenticate` request for a User SSH key or
/// repository Deploy key and return the standard JSON response payload.
pub async fn authenticate_git_lfs_ssh(
  pool : @database.Database,
  root : String,
  credential : SshCredential,
  repo : @domain.RepoId,
  operation : @repository.RepoOperation,
  origin? : String,
) -> String {
  let scope = authorize_git_operation(pool, credential, repo, operation)
  @repository.require_current_scope(pool, scope)
  let (actor_id, deploy_key_id, is_deploy, key_id) = match credential {
    UserKey(id) => (Some(ssh_key_user(pool, id).id.0), None, false, id)
    DeployKey(id) => (None, Some(id), true, id)
  }
  @queries.record_usage(pool, key_id, is_deploy)
  let base = resolve_lfs_http_origin(pool, origin)
  let cas_service = @cas.Service::new(pool, root)
  let (token, expires_in) = cas_service.issue_ssh_lfs_token(
    scope.id,
    write=operation == @repository.Write,
    actor_id?,
    deploy_key_id?,
  )
  let payload : Json = {
    "href": "\{base}/\{scope.repo.path()}.git/info/lfs",
    "header": { "Authorization": "Bearer \{token}" },
    "expires_in": expires_in,
  }
  payload.stringify()
}

///|
pub async fn add_ssh_key(
  pool : @database.Database,
  user : @domain.CurrentUser,
  title : String,
  key : SshPublicKey,
) -> Int64 {
  guard !title.trim().is_empty() && title.length() <= 200 else {
    raise @domain.BadRequest(
      message="key title must contain 1 to 200 characters",
    )
  }
  let key = parse_ssh_public_key(key.public_key)
  pool.with_transaction(tx => {
    require_unused_public_key(tx, key)
    guard @queries.insert_user_key(
        tx,
        user.id,
        title,
        key.public_key,
        key.fingerprint,
      )
      is Some(result) else {
      raise @domain.BadRequest(
        message="this public key is already registered (possibly revoked)",
      )
    }
    result
  })
}

///|
async fn ssh_key_user(
  pool : @database.Database,
  key_id : Int64,
) -> @domain.CurrentUser {
  guard @queries.active_key_user(pool, key_id) is Some(result) else {
    raise @domain.Unauthorized(message="SSH key is not authorized")
  }
  result
}

///|
pub async fn authorized_ssh_key(
  pool : @database.Database,
  key : SshPublicKey,
) -> String? {
  let row = @queries.authorized_user_key(pool, key.public_key)
  if row is Some((id, public_key)) {
    return Some(
      "restrict,command=\"/usr/local/bin/moonhub ssh-serve \{id}\" \{public_key}",
    )
  }
  let row = @queries.authorized_deploy_key(pool, key.public_key)
  guard row is Some((id, public_key)) else { return None }
  Some(
    "restrict,command=\"/usr/local/bin/moonhub ssh-serve deploy:\{id}\" \{public_key}",
  )
}

///|
pub async fn serve_git_ssh(
  pool : @database.Database,
  credential : SshCredential,
  root : String,
  read_idle_timeout_seconds~ : Int32 = 120,
  read_max_seconds~ : Int32 = 3600,
) -> Int32 {
  guard read_idle_timeout_seconds >= 1 &&
    read_idle_timeout_seconds <= 2147483 &&
    read_max_seconds >= 1 &&
    read_max_seconds <= 2147483 else {
    raise @domain.BadRequest(
      message="SSH read timeouts must be between 1 and 2147483 seconds",
    )
  }
  let command = @env.get_env_var("SSH_ORIGINAL_COMMAND").unwrap_or("")
  if command.is_empty() {
    let name = match credential {
      UserKey(id) => ssh_key_user(pool, id).name_key
      DeployKey(id) => {
        let (scope, _) = deploy_key_binding(pool, id)
        "deploy key for \{scope.repo.path()}"
      }
    }
    @stdio.stderr.write("Authenticated as \{name}. Shell access is disabled.\n")
    return 0
  }
  let request = parse_ssh_request(command)
  if request.kind is LfsAuthenticate {
    let payload = authenticate_git_lfs_ssh(
      pool,
      root,
      credential,
      request.repo,
      request.operation,
    )
    @stdio.stdout.write(payload + "\n")
    return 0
  }
  let scope = authorize_git_operation(
    pool,
    credential,
    request.repo,
    request.operation,
  )
  let lock = if request.operation == @repository.Write {
    @repository.repository_write_lock(root, scope.repo)
  } else {
    @repository.repository_reader_lock(root, scope.id)
  }
  defer lock.close()
  ignore(
    authorize_git_operation(pool, credential, request.repo, request.operation),
  )
  @repository.require_current_scope(pool, scope)
  let git_dir = @repository.resolve_repository_dir(root, scope.repo)
  if request.operation == @repository.Write {
    @repository.recover_ref_events_locked(pool, scope, git_dir)
  }
  let git_command = match request.operation {
    @repository.Read => "upload-pack"
    @repository.Write => "receive-pack"
  }
  let environment = { "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8" }
  let protected_args = @git_transport.restricted_git_args()
  if request.operation == @repository.Write {
    // The directory is deployment-owned, never a hook supplied by a repository.
    let hooks = @env.get_env_var("MOONHUB_HOOKS_PATH").unwrap_or(
      "/usr/local/lib/moonhub/hooks",
    )
    for name in ["pre-receive", "reference-transaction"] {
      guard @fs.kind("\{hooks}/\{name}", follow_symlink=false) is Regular &&
        @fs.can_execute("\{hooks}/\{name}") else {
        raise @domain.BadRequest(
          message="Moonhub receive hooks must be installed and executable",
        )
      }
    }
    protected_args.push("-c")
    protected_args.push("core.hooksPath=\{hooks}")
    environment["MOONHUB_KEY_ID"] = credential.argument()
    environment["MOONHUB_PUSH_ID"] = @identity.random_hex(16)
    environment["MOONHUB_REPOSITORY"] = request.repo.path()
    for key, value in pool.git_hook_environment() {
      environment[key] = value
    }
    environment["MOONHUB_BIN"] = @env.get_env_var("MOONHUB_BIN").unwrap_or(
      "/usr/local/bin/moonhub",
    )
  }
  if @env.get_env_var("GIT_PROTOCOL")
    is Some("version=0" | "version=1" | "version=2" as version) {
    environment["GIT_PROTOCOL"] = version
  }
  // Filesystem checks and event recovery may yield; do not start a transfer
  // using authorization from before a revocation or access-mode change.
  ignore(
    authorize_git_operation(pool, credential, request.repo, request.operation),
  )
  @repository.require_current_scope(pool, scope)
  {
    let (deploy, key_id) = match credential {
      UserKey(id) => (false, id)
      DeployKey(id) => (true, id)
    }
    @queries.record_usage(pool, key_id, deploy)
  }
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM, SIGHUP])
  let git = @env.get_env_var("MOONHUB_GIT").unwrap_or("git")
  let args = [..protected_args, git_command]
  if request.operation == @repository.Read {
    args.push("--timeout=\{read_idle_timeout_seconds}")
    args.push(git_dir)
    // The deadline includes startup. The group reaps Git on every exit path
    // before the outer defer releases the original repository's reader lock.
    return @async.with_timeout(
      read_max_seconds * 1000,
      () => {
        @async.with_task_group(group => {
          group.spawn_bg(no_wait=true, () => {
            for ;; {
              ignore(
                authorize_git_operation(
                  pool,
                  credential,
                  request.repo,
                  request.operation,
                ),
              )
              @repository.require_current_scope(pool, scope)
              @async.sleep(1000)
            }
          })
          let process = @process.spawn(
            group,
            git,
            args,
            inherit_env=false,
            extra_env=environment,
            stdin=@stdio.stdin,
            stdout=@stdio.stdout,
            stderr=@stdio.stderr,
            cancel_handler=@process.graceful_cancel(timeout=5000),
          )
          process.wait()
        })
      },
      error=@domain.BadRequest(message="SSH read exceeded its maximum duration"),
    )
  }
  args.push(git_dir)
  let code = @process.run(
    git,
    args,
    inherit_env=false,
    extra_env=environment,
    stdin=@stdio.stdin,
    stdout=@stdio.stdout,
    stderr=@stdio.stderr,
  )
  if request.operation == @repository.Write {
    @repository.recover_ref_events_locked(pool, scope, git_dir)
  }
  code
}
