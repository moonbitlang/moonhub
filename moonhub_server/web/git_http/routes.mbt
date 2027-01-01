///|
priv enum Service {
  UploadPack
  ReceivePack
}

///|
fn Service::command(self : Service) -> String {
  match self {
    UploadPack => "upload-pack"
    ReceivePack => "receive-pack"
  }
}

///|
priv suberror GitHttpError {
  BodyTooLarge
  SourceTooLarge
  BodyTimedOut
  UnsupportedMediaType
  TransferCapacity
  GitFailed
}

///|
priv struct TransferConfig {
  staging_slots : Int32
  read_slots : Int32
  write_slots : Int32
  chunk_timeout_ms : Int32
  receive_timeout_ms : Int32
  upload_timeout_ms : Int32
}

///|
fn parse_slot_limit(
  raw : String?,
  default_value : Int32,
  min_value : Int32,
  max_value : Int32,
) -> Int32 {
  match raw {
    Some(text) => {
      let trimmed = text.trim()
      if trimmed.is_empty() {
        default_value
      } else {
        let parsed = Some(@string.parse_int(trimmed)) catch { _ => None }
        match parsed {
          Some(value) if value < min_value => min_value
          Some(value) if value > max_value => max_value
          Some(value) => value
          None => default_value
        }
      }
    }
    None => default_value
  }
}

///|
fn default_transfer_config() -> TransferConfig {
  {
    staging_slots: parse_slot_limit(
      @env.get_env_var("MOONHUB_GIT_HTTP_STAGING_SLOTS"),
      16,
      1,
      64,
    ),
    read_slots: parse_slot_limit(
      @env.get_env_var("MOONHUB_GIT_HTTP_READ_SLOTS"),
      8,
      1,
      32,
    ),
    write_slots: parse_slot_limit(
      @env.get_env_var("MOONHUB_GIT_HTTP_WRITE_SLOTS"),
      4,
      1,
      16,
    ),
    chunk_timeout_ms: 30000,
    receive_timeout_ms: 600000,
    upload_timeout_ms: 30000,
  }
}

///|
fn git_http_module_with_config(config : TransferConfig) -> @moonback.Module {
  Module(ctx => {
    let pool = ctx.require(@web_context.config_db_pool)
    let root = ctx.require(@web_context.config_root)
    let binary = ctx.require(@web_context.git_hook_binary_key)
    let cas_service = ctx
      .resolve(@web_context.cas_service_key)
      .unwrap_or_else(() => @cas.Service::new(pool, root))
    let configured_origin = ctx
      .config()
      .get_custom(@web_context.git_https_origin_key)
      .unwrap_or(None)
    let staging = @async.Semaphore(config.staging_slots)
    let reads = @async.Semaphore(config.read_slots)
    let writes = @async.Semaphore(config.write_slots)
    let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
    let source = "/-/ci-source/:attempt/:owner/:repo"
    ctx.get(source + "/info/refs", (req, res) => {
      serve_source_git(
        coordinator, root, staging, reads, config, req, res, true,
      )
    })
    ctx.post(source + "/git-upload-pack", (req, res) => {
      serve_source_git(
        coordinator, root, staging, reads, config, req, res, false,
      )
    })
    for service in [UploadPack, ReceivePack] {
      ctx.post("/:owner/:repo/git-" + service.command(), (req, res) => {
        serve(
          pool,
          root,
          binary,
          staging,
          reads,
          writes,
          config,
          req,
          res,
          Some(service),
        )
      })
    }
    ctx.get("/:owner/:repo/info/refs", (req, res) => {
      serve(pool, root, binary, staging, reads, writes, config, req, res, None)
    })
    install_lfs_routes(ctx, pool, cas_service, configured_origin, reads, writes)
  })
}

///|
pub let git_http_module : @moonback.Module = Module(ctx => {
  ctx.use_(git_http_module_with_config(default_transfer_config()))
})

///|
async fn serve(
  pool : @database.Database,
  root : String,
  binary : String,
  staging : @async.Semaphore,
  reads : @async.Semaphore,
  writes : @async.Semaphore,
  config : TransferConfig,
  req : @moonback.Request,
  res : @moonback.Responder,
  rpc : Service?,
) -> Unit {
  let mut started = false
  try {
    let owner = req.params["owner"]
    let name = req.params["repo"]
    let repo = @domain.parse_transport_repo("\{owner}/\{name}")
    let advertisement = rpc is None
    let service = match rpc {
      Some(service) => service
      None =>
        match req.query().get("service") {
          Some("git-upload-pack") => UploadPack
          Some("git-receive-pack") => ReceivePack
          _ => raise @domain.Forbidden(message="unsupported Git service")
        }
    }
    let command = service.command()
    let suffix = if advertisement { "info/refs" } else { "git-" + command }
    let expected = if name.has_suffix(".git") {
      "/\{repo.path()}.git/\{suffix}"
    } else {
      "/\{repo.path()}/\{suffix}"
    }
    guard req.path == expected else {
      raise @domain.NotFound(message="repository not found")
    }
    if !advertisement {
      guard req.headers.get("Content-Type") ==
        Some("application/x-git-\{command}-request") else {
        raise UnsupportedMediaType
      }
    }
    let credential = credential(req)
    let (actor, scope) = authorize(pool, repo, credential, service)
    let recheck = () => {
      let (_, current) = authorize(pool, repo, credential, service)
      guard current.id == scope.id && current.team_id == scope.team_id else {
        raise @domain.NotFound(message="repository has changed")
      }
    }
    let protocol = if service is UploadPack {
      requested_version(req.headers.get("Git-Protocol"))
    } else {
      0
    }
    let response_type = if advertisement { "advertisement" } else { "result" }
    let respond = async fn() {
      let writer = res.respond(headers={
        "Cache-Control": "no-store",
        "Content-Type": "application/x-git-\{command}-\{response_type}",
      })
      started = true
      writer
    }
    if advertisement {
      guard reads.try_acquire() else { raise TransferCapacity }
      defer reads.release()
      read_exchange(
        pool,
        root,
        actor,
        scope,
        service,
        protocol,
        None,
        recheck,
        respond,
      )
    } else {
      // Bound request-body staging separately from Git execution so slow
      // uploads cannot starve unrelated reads or writes while spooling.
      guard staging.try_acquire() else { raise TransferCapacity }
      defer staging.release()
      let directory = @fs.tmpdir(prefix="moonhub-git-http-")
      defer @async.protect_from_cancel(() => {
        @fs.rmdir(directory, recursive=true)
      })
      let input = spool_request(
        req,
        directory,
        service,
        chunk_timeout_ms=config.chunk_timeout_ms,
        receive_timeout_ms=config.receive_timeout_ms,
        upload_timeout_ms=config.upload_timeout_ms,
      )
      let slots = if service is ReceivePack { writes } else { reads }
      guard slots.try_acquire() else { raise TransferCapacity }
      defer slots.release()
      match service {
        UploadPack =>
          read_exchange(
            pool,
            root,
            actor,
            scope,
            service,
            protocol,
            Some(input),
            recheck,
            respond,
          )
        ReceivePack => {
          guard (actor, credential) is (Some(actor), Some(credential)) else {
            raise @domain.Unauthorized(message="Git access token required")
          }
          receive_exchange(
            pool, root, binary, actor, scope, credential, directory, input, recheck,
            respond,
          )
        }
      }
    }
  } catch {
    err => {
      if started || @async.is_being_cancelled() {
        raise err
      }
      send_git_error(res, err)
    }
  }
}

///|
async fn send_git_error(res : @moonback.Responder, err : Error) -> Unit {
  let (status, message) = match err {
    @domain.Unauthorized(_) => (401, "Git access token required")
    @domain.Forbidden(message~) => (403, message)
    @domain.NotFound(_) => (404, "repository not found")
    @domain.BadRequest(message~) => (400, message)
    BodyTooLarge => (413, "Git request exceeds limit")
    SourceTooLarge => (413, "Git source exceeds the transfer limit")
    BodyTimedOut => (408, "Git request timed out")
    UnsupportedMediaType => (415, "unsupported Git request content")
    TransferCapacity => (503, "Git transfer capacity reached")
    _ =>
      match @web_context.repository_busy_error(err) {
        Some(busy) => (503, busy)
        None => {
          println("git http transport failed: \{err}")
          (500, "Git transport failed")
        }
      }
  }
  let body = @utf8.encode(message + "\n")
  let headers = @moonback.MutHeaders()
  headers.set("Cache-Control", "no-store")
  headers.set("Connection", "close")
  headers.set("Content-Type", "text/plain; charset=utf-8")
  headers.set("Content-Length", body.length().to_string())
  if status == 401 {
    headers.set("WWW-Authenticate", "Basic realm=\"MoonHub Git\"")
  } else if status == 503 {
    headers.set("Retry-After", "2")
  }
  let writer = res.respond(status~, headers=headers.to_immut())
  writer.write(body)
  writer.flush()
}

///|
fn requested_version(header : StringView?) -> Int32 {
  let mut version = 0
  if header is Some(header) && header.length() <= 1024 {
    for field in header.split(":") {
      if field == "version=2" {
        return 2
      }
      if field == "version=1" {
        version = 1
      }
    }
  }
  version
}
