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
pub let git_http_module : @moonback.Module = Module(ctx => {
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
  let reads = @async.Semaphore(8)
  let writes = @async.Semaphore(4)
  let coordinator = ctx.require(@web_context.pipeline_coordinator_key)
  let source = "/-/ci-source/:attempt/:owner/:repo"
  ctx.get(source + "/info/refs", (req, res) => {
    serve_source_git(coordinator, root, reads, req, res, true)
  })
  ctx.post(source + "/git-upload-pack", (req, res) => {
    serve_source_git(coordinator, root, reads, req, res, false)
  })
  for service in [UploadPack, ReceivePack] {
    ctx.post("/:owner/:repo/git-" + service.command(), (req, res) => {
      serve(pool, root, binary, reads, writes, req, res, Some(service))
    })
  }
  ctx.get("/:owner/:repo/info/refs", (req, res) => {
    serve(pool, root, binary, reads, writes, req, res, None)
  })
  install_lfs_routes(ctx, pool, cas_service, configured_origin, reads, writes)
})

///|
async fn serve(
  pool : @database.Database,
  root : String,
  binary : String,
  reads : @async.Semaphore,
  writes : @async.Semaphore,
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
    let slots = if service is ReceivePack && !advertisement {
      writes
    } else {
      reads
    }
    guard slots.try_acquire() else { raise TransferCapacity }
    defer slots.release()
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
      let directory = @fs.tmpdir(prefix="moonhub-git-http-")
      defer @async.protect_from_cancel(() => {
        @fs.rmdir(directory, recursive=true)
      })
      let input = spool_request(req, directory, service)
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
  let headers = @moonback.MutHeaders()
  headers.set("Cache-Control", "no-store")
  headers.set("Connection", "close")
  if status == 401 {
    headers.set("WWW-Authenticate", "Basic realm=\"MoonHub Git\"")
  } else if status == 503 {
    headers.set("Retry-After", "2")
  }
  res.send_text(message + "\n", status~, headers=headers.to_immut())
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
