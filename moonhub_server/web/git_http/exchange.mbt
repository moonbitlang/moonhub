///|
async fn spool_request(
  req : @moonback.Request,
  directory : String,
  service : Service,
  chunk_timeout_ms~ : Int32 = 30000,
  receive_timeout_ms~ : Int32 = 600000,
  upload_timeout_ms~ : Int32 = 30000,
) -> String {
  let compressed = match req.headers.get("Content-Encoding") {
    None | Some("identity") => false
    Some("gzip" | "x-gzip") if service is UploadPack => true
    _ => raise UnsupportedMediaType
  }
  let limit = if service is ReceivePack {
    @git_transport.max_pack_bytes
  } else {
    10485760
  }
  if req.headers.get("Content-Length") is Some(length) {
    let size = @string.parse_int64(length) catch { _ => raise BodyTooLarge }
    guard size <= limit.to_int64() else { raise BodyTooLarge }
  }
  let input = directory + "/request"
  let reader = req.body.reader(no_buffer=true)
  @async.with_timeout(
    if service is ReceivePack {
      receive_timeout_ms
    } else {
      upload_timeout_ms
    },
    () => spool_body(reader, input, limit, chunk_timeout_ms~),
    error=BodyTimedOut,
  )
  if compressed {
    let output = directory + "/decoded"
    let file = @fs.open(input, mode=ReadOnly)
    defer file.close()
    let decoder = @gzip.Decoder(file)
    spool_body(decoder, output, limit, chunk_timeout_ms~) catch {
      BodyTooLarge as err => raise err
      err if @async.is_being_cancelled() => raise err
      _ => raise @domain.BadRequest(message="invalid gzip Git request")
    }
    output
  } else {
    input
  }
}

///|
async fn spool_body(
  reader : &@io.Reader,
  path : String,
  limit : Int32,
  chunk_timeout_ms~ : Int32 = 30000,
) -> Unit {
  let file = @fs.open(
    path,
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
  )
  defer file.close()
  let mut size = 0
  while @async.with_timeout(
          chunk_timeout_ms,
          () => reader.read_some(max_len=65536),
          error=BodyTimedOut,
        )
        is Some(chunk) {
    size += chunk.length()
    guard size <= limit else { raise BodyTooLarge }
    file.write(chunk)
  }
}

///|
async fn read_exchange(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser?,
  scope : @repository.RepositoryScope,
  service : Service,
  protocol : Int32,
  input : String?,
  recheck : async () -> Unit,
  respond : async () -> &@moonback.WriteFlusher,
) -> Unit {
  let (lock, dir) = @repository.open_repository_read(pool, root, actor, scope)
  defer lock.close()
  recheck()
  @async.with_timeout(3600000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        for ;; {
          @async.sleep(1000)
          recheck()
        }
      })
      git_exchange(service, dir, protocol, input, git_environment(), respond)
    })
  })
}

///|
async fn receive_exchange(
  pool : @database.Database,
  root : String,
  binary : String,
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  credential : Credential,
  directory : String,
  input : String,
  recheck : async () -> Unit,
  respond : async () -> &@moonback.WriteFlusher,
) -> Unit {
  let context = directory + "/context.json"
  @fs.write_file(
    context,
    ToJson::to_json(@git_transport.GitHttpContext::{
      token_hash: credential.token_hash,
      repository: scope.repo.path(),
      push_id: @identity.random_hex(16),
    }).stringify(),
    permission=0o600,
  )
  @fs.write_file(
    directory + "/pre-receive",
    "#!/bin/sh\nexec \"$MOONHUB_BIN\" git-http-hook \"$MOONHUB_GIT_HTTP_CONTEXT\" check\n",
    permission=0o700,
  )
  @fs.write_file(
    directory + "/reference-transaction",
    "#!/bin/sh\nexec \"$MOONHUB_BIN\" git-http-hook \"$MOONHUB_GIT_HTTP_CONTEXT\" \"$1\"\n",
    permission=0o700,
  )
  let env = git_environment()
  for key, value in pool.git_hook_environment() {
    env[key] = value
  }
  env["MOONHUB_BIN"] = binary
  env["MOONHUB_GIT_HTTP_CONTEXT"] = context
  env["GIT_COMMITTER_NAME"] = actor.name_key
  env["GIT_COMMITTER_EMAIL"] = actor.name_key + "@moonhub"
  @repository.with_repository_write(pool, root, actor, scope, (scope, dir) => {
    recheck()
    @async.with_timeout(600000, () => {
      git_exchange(
        ReceivePack,
        dir,
        0,
        Some(input),
        env,
        respond,
        hooks=directory,
      )
    })
    @repository.recover_ref_events_locked(pool, scope, dir)
  })
}

///|
fn git_environment() -> Map[String, String] {
  {
    "PATH": "/usr/bin:/bin",
    "LANG": "C.UTF-8",
    "HOME": "/nonexistent",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
  }
}

///|
async fn git_exchange(
  service : Service,
  dir : String,
  protocol : Int32,
  input : String?,
  env : Map[String, String],
  respond : async () -> &@moonback.WriteFlusher,
  hooks? : String,
  source_limit? : Int64,
) -> Unit {
  let command = service.command()
  let args = @git_transport.restricted_git_args()
  if hooks is Some(hooks) {
    args.push("-c")
    args.push("core.hooksPath=" + hooks)
  }
  if source_limit is Some(_) {
    args.push_iter(
      ["-c", "pack.threads=1", "-c", "uploadpack.allowFilter=false"].iter(),
    )
  }
  args.push(command)
  args.push(
    if input is Some(_) {
      "--stateless-rpc"
    } else {
      "--http-backend-info-refs"
    },
  )
  if service is UploadPack {
    args.push("--timeout=120")
    env["GIT_PROTOCOL"] = "version=\{protocol}"
  }
  args.push(dir)
  @async.with_task_group(group => {
    let (reader, output) = @process.read_from_process()
    defer reader.close()
    let process = @process.spawn(
      group,
      "git",
      args,
      inherit_env=false,
      extra_env=env,
      stdin=@process.redirect_from_file(input.unwrap_or("/dev/null")),
      stdout=output,
      stderr=@process.redirect_to_file("/dev/null"),
      cancel_handler=@process.graceful_cancel(timeout=5000),
    )
    let first = reader.read_some(max_len=65536)
    if first is None {
      guard process.wait() == 0 else { raise GitFailed }
    }
    let writer = respond()
    if input is None && protocol != 2 {
      writer.write(
        if service is UploadPack {
          b"001e# service=git-upload-pack\n0000"
        } else {
          b"001f# service=git-receive-pack\n0000"
        },
      )
    }
    if first is Some(first) {
      let mut size = first.length().to_int64()
      @async.with_timeout(30000, () => {
        writer.write(first)
        if source_limit is Some(_) {
          writer.flush()
        }
      })
      while reader.read_some(max_len=65536) is Some(chunk) {
        size += chunk.length().to_int64()
        guard !(source_limit is Some(limit) && size > limit) else {
          raise SourceTooLarge
        }
        @async.with_timeout(30000, () => writer.write(chunk))
      }
    }
    guard process.wait() == 0 else { raise GitFailed }
  })
}
