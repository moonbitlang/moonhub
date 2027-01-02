///|
let lfs_media_type : String = "application/vnd.git-lfs+json"

///|
priv struct LfsBatchObjectInput {
  oid : String
  size : Int64
}

///|
priv struct LfsBatchRequest {
  operation : String
  transfers : Array[String]?
  hash_algo : String?
  objects : Array[LfsBatchObjectInput]
}

///|
priv struct LfsVerifyRequest {
  oid : String
  size : Int64
}

///|
priv struct CasMissingRequest {
  oids : Array[String]
}

///|
priv struct CasPutManifestRequest {
  entries : Array[@cas.ManifestEntry]
}

///|
fn parse_json_int64(value : Json) -> Int64 raise {
  match value {
    Number(n, repr~) => {
      if repr is Some(raw) {
        if !raw.contains(".") && !raw.contains("e") && !raw.contains("E") {
          let parsed = Some(@string.parse_int64(raw)) catch { _ => None }
          if parsed is Some(v) && v >= 0L {
            return v
          }
        }
      }
      if n >= 0.0 && n <= 9007199254740991.0 && n.floor() == n {
        return n.to_int64()
      }
      raise @domain.BadRequest(message="invalid integer size field")
    }
    _ => raise @domain.BadRequest(message="size must be a non-negative integer")
  }
}

///|
fn parse_lfs_batch_request(raw : Json) -> LfsBatchRequest raise {
  guard raw is Object(map) else {
    raise @domain.BadRequest(message="invalid Git LFS batch payload")
  }
  guard map.get("operation") is Some(String(operation)) else {
    raise @domain.BadRequest(message="missing Git LFS batch operation")
  }
  let transfers : Array[String]? = match map.get("transfers") {
    None | Some(Null) => None
    Some(Array(items)) => {
      let out : Array[String] = []
      for item in items {
        guard item is String(name) else {
          raise @domain.BadRequest(message="invalid Git LFS transfer adapter")
        }
        out.push(name)
      }
      Some(out)
    }
    _ => raise @domain.BadRequest(message="invalid Git LFS transfers field")
  }
  let hash_algo : String? = match map.get("hash_algo") {
    None | Some(Null) => None
    Some(String(algo)) => Some(algo)
    _ => raise @domain.BadRequest(message="invalid Git LFS hash_algo field")
  }
  guard map.get("objects") is Some(Array(raw_objects)) else {
    raise @domain.BadRequest(message="missing Git LFS objects list")
  }
  let objects : Array[LfsBatchObjectInput] = []
  for item in raw_objects {
    guard item is Object(obj) &&
      obj.get("oid") is Some(String(oid)) &&
      obj.get("size") is Some(raw_size) else {
      raise @domain.BadRequest(message="invalid Git LFS object entry")
    }
    objects.push({ oid, size: parse_json_int64(raw_size), })
  }
  { operation, transfers, hash_algo, objects, }
}

///|
fn parse_lfs_verify_request(raw : Json) -> LfsVerifyRequest raise {
  guard raw is Object(map) &&
    map.get("oid") is Some(String(oid)) &&
    map.get("size") is Some(raw_size) else {
    raise @domain.BadRequest(message="invalid Git LFS verify payload")
  }
  { oid, size: parse_json_int64(raw_size), }
}

///|
fn parse_cas_missing_request(raw : Json) -> CasMissingRequest raise {
  guard raw is Object(map) && map.get("oids") is Some(Array(raw_oids)) else {
    raise @domain.BadRequest(message="invalid CAS missing request")
  }
  let oids : Array[String] = []
  for item in raw_oids {
    guard item is String(oid) else {
      raise @domain.BadRequest(message="invalid CAS oid entry")
    }
    oids.push(oid)
  }
  { oids, }
}

///|
fn parse_cas_put_manifest_request(raw : Json) -> CasPutManifestRequest raise {
  guard raw is Object(map) && map.get("entries") is Some(Array(raw_entries)) else {
    raise @domain.BadRequest(message="invalid CAS manifest payload")
  }
  let entries : Array[@cas.ManifestEntry] = []
  for item in raw_entries {
    guard item is Object(obj) &&
      obj.get("path") is Some(String(path)) &&
      obj.get("oid") is Some(String(oid)) &&
      obj.get("size") is Some(raw_size) &&
      obj.get("content_type") is Some(String(content_type)) else {
      raise @domain.BadRequest(message="invalid CAS manifest entry")
    }
    entries.push({ path, oid, size: parse_json_int64(raw_size), content_type, })
  }
  { entries, }
}

///|
priv enum LfsAuth {
  Anonymous
  BasicToken(Credential)
  BearerPat(String)
  BearerSshLfs(String)
}

///|
fn parse_lfs_auth(req : @moonback.Request) -> LfsAuth raise {
  guard req.headers.get("Authorization") is Some(header) else {
    return Anonymous
  }
  guard header.length() <= 1024 &&
    header.split_once(" ") is Some((scheme, value)) else {
    raise @domain.Unauthorized(message="invalid LFS authorization header")
  }
  let scheme = scheme.to_owned().to_lower()
  let value = value.trim().to_owned()
  match scheme {
    "basic" => {
      let decoded = @utf8.decode(@base64.decode(value)) catch {
        _ => raise @domain.Unauthorized(message="invalid Git credentials")
      }
      guard decoded.split_once(":") is Some((username, token)) &&
        @identity.valid_access_token(token.to_owned()) else {
        raise @domain.Unauthorized(message="invalid Git credentials")
      }
      BasicToken({
        username: username.to_owned(),
        token_hash: @identity.hash_token(token.to_owned()),
      })
    }
    "bearer" =>
      if value.has_prefix("mhlfs_") {
        BearerSshLfs(value)
      } else if @identity.valid_access_token(value) {
        BearerPat(@identity.hash_token(value))
      } else {
        raise @domain.Unauthorized(message="invalid LFS bearer token")
      }
    _ =>
      raise @domain.Unauthorized(message="unsupported LFS authorization scheme")
  }
}

///|
fn parse_lfs_repo(req : @moonback.Request) -> @domain.RepoId raise {
  let owner = req.params["owner"]
  let name = req.params["repo"]
  let raw = if name.has_suffix(".git") {
    "\{owner}/\{name}"
  } else {
    "\{owner}/\{name}.git"
  }
  @domain.parse_transport_repo(raw)
}

///|
fn request_lfs_origin(
  req : @moonback.Request,
  configured_origin : String?,
) -> String {
  match configured_origin {
    Some(origin) if !origin.is_empty() =>
      if origin.has_suffix("/") {
        origin[:origin.length() - 1].to_owned()
      } else {
        origin
      }
    _ => {
      let host = req.headers.get("Host").unwrap_or("127.0.0.1:8080")
      let scheme = match req.headers.get("X-Forwarded-Proto") {
        Some("https") => "https"
        Some("http") => "http"
        _ =>
          if host.has_prefix("127.0.0.1") ||
            host.has_prefix("localhost") ||
            host.has_prefix("[::1]") {
            "http"
          } else {
            "https"
          }
      }
      "\{scheme}://\{host}"
    }
  }
}

///|
async fn authorize_lfs(
  pool : @database.Database,
  cas_service : @cas.Service,
  repo : @domain.RepoId,
  auth : LfsAuth,
  write~ : Bool,
) -> (@domain.CurrentUser?, @repository.RepositoryScope) {
  match auth {
    BasicToken(cred) => {
      let actor = @identity.authenticate_git_token(
        pool,
        cred.token_hash,
        write~,
      )
      guard cred.username == actor.name_key else {
        raise @domain.Unauthorized(message="invalid Git credentials")
      }
      if write {
        @repository.authorize_repository(pool, actor, repo, @repository.Write)
      }
      (Some(actor), @repository.repository_scope(pool, actor, repo))
    }
    BearerPat(token_hash) => {
      let actor = @identity.authenticate_git_token(pool, token_hash, write~)
      if write {
        @repository.authorize_repository(pool, actor, repo, @repository.Write)
      }
      (Some(actor), @repository.repository_scope(pool, actor, repo))
    }
    BearerSshLfs(token) => {
      guard cas_service.resolve_ssh_lfs_token(token, repo, write~)
        is Some((grant, scope)) else {
        raise @domain.Unauthorized(message="invalid or expired LFS token")
      }
      if grant.actor_id is Some(uid) {
        guard cas_service.active_user_name_key(uid) is Some(name_key) else {
          raise @domain.Unauthorized(message="account is no longer active")
        }
        let actor = @identity.active_user_by_name(pool, name_key)
        let op = if write { @repository.Write } else { @repository.Read }
        @repository.authorize_repository(pool, actor, repo, op)
        let verified = @repository.repository_scope(pool, actor, repo)
        guard verified.id == scope.id else {
          raise @domain.Unauthorized(message="repository changed")
        }
        (Some(actor), verified)
      } else if grant.deploy_key_id is Some(kid) {
        guard cas_service.deploy_key_valid(kid, scope.id, require_write=write) else {
          raise @domain.Unauthorized(
            message="deploy key is no longer authorized",
          )
        }
        (None, scope)
      } else {
        raise @domain.Unauthorized(message="invalid LFS token principal")
      }
    }
    Anonymous => {
      guard !write else {
        raise @domain.Unauthorized(message="Git LFS credentials required")
      }
      let scope = @repository.readable_repository_scope(pool, None, repo) catch {
        @domain.NotFound(_) =>
          raise @domain.Unauthorized(message="Git LFS credentials required")
        err => raise err
      }
      (None, scope)
    }
  }
}

///|
async fn read_json_body(req : @moonback.Request, max_bytes : Int32) -> Json {
  let reader = req.body.reader(no_buffer=true)
  let bytes : Array[Byte] = []
  while @async.with_timeout(
          30000,
          () => reader.read_some(max_len=65536),
          error=BodyTimedOut,
        )
        is Some(chunk) {
    guard bytes.length() + chunk.length() <= max_bytes else {
      raise BodyTooLarge
    }
    bytes.append(chunk.to_array())
  }
  let text = @utf8.decode(Bytes::from_array(bytes)) catch {
    _ => raise @domain.BadRequest(message="invalid UTF-8 JSON body")
  }
  @json.parse(text) catch {
    _ => raise @domain.BadRequest(message="invalid JSON body")
  }
}

///|
async fn send_lfs_json(
  res : @moonback.Responder,
  status : Int32,
  payload : Json,
  media_type~ : String = lfs_media_type,
  authenticate~ : Bool = false,
) -> Unit {
  let headers : Map[String, String] = {
    "Cache-Control": "no-store",
    "Content-Type": media_type,
  }
  if authenticate {
    headers["WWW-Authenticate"] = "Basic realm=\"MoonHub\""
  }
  let body = @utf8.encode(payload.stringify())
  let writer = res.respond(status~, headers~)
  writer.write(body)
  writer.flush()
}

///|
async fn send_lfs_error(
  res : @moonback.Responder,
  err : Error,
  media_type~ : String = lfs_media_type,
) -> Unit {
  match err {
    @domain.Unauthorized(message~) =>
      send_lfs_json(
        res,
        401,
        { "message": message },
        media_type~,
        authenticate=true,
      )
    @domain.Forbidden(message~) =>
      send_lfs_json(res, 403, { "message": message }, media_type~)
    @domain.NotFound(message~) =>
      send_lfs_json(res, 404, { "message": message }, media_type~)
    @domain.BadRequest(message~) =>
      send_lfs_json(res, 422, { "message": message }, media_type~)
    BodyTooLarge =>
      send_lfs_json(
        res,
        413,
        { "message": "request body exceeds limit" },
        media_type~,
      )
    BodyTimedOut =>
      send_lfs_json(
        res,
        408,
        { "message": "request body timed out" },
        media_type~,
      )
    TransferCapacity =>
      send_lfs_json(
        res,
        503,
        { "message": "LFS transfer capacity exceeded" },
        media_type~,
      )
    _ =>
      send_lfs_json(res, 500, { "message": "LFS request failed" }, media_type~)
  }
}

///|
fn install_lfs_routes(
  ctx : @moonback.ModuleContext,
  pool : @database.Database,
  cas_service : @cas.Service,
  configured_origin : String?,
  reads : @async.Semaphore,
  writes : @async.Semaphore,
) -> Unit raise {
  // Standard Git LFS Batch API: POST /:owner/:repo[.git]/info/lfs/objects/batch
  ctx.post("/:owner/:repo/info/lfs/objects/batch", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let raw = read_json_body(req, 1048576)
      let batch = parse_lfs_batch_request(raw)
      let write = match batch.operation {
        "upload" => true
        "download" => false
        _ =>
          raise @domain.BadRequest(
            message="unsupported Git LFS batch operation",
          )
      }
      if batch.hash_algo is Some(algo) && algo != "sha256" {
        raise @domain.BadRequest(message="only sha256 hash_algo is supported")
      }
      let requested_transfers = batch.transfers.unwrap_or(["basic"])
      let supports_basic = requested_transfers.is_empty() ||
        requested_transfers.contains("basic")
      let supports_xet = requested_transfers.contains("moonhub-xet")
      guard supports_basic || supports_xet else {
        raise @domain.BadRequest(message="unsupported Git LFS transfer adapter")
      }
      guard batch.objects.length() <= @cas.max_batch_objects else {
        raise @domain.BadRequest(message="batch exceeds 100 object limit")
      }
      let auth = parse_lfs_auth(req)
      let (actor, scope) = authorize_lfs(pool, cas_service, repo, auth, write~)
      let origin = request_lfs_origin(req, configured_origin)
      let repo_lfs_base = "\{origin}/\{scope.repo.path()}.git/info/lfs"
      let mut use_xet = false
      if supports_xet {
        if !supports_basic {
          use_xet = true
        } else if write {
          for obj in batch.objects {
            if obj.size >= @cas.default_xet_threshold_bytes {
              use_xet = true
              break
            }
          }
        } else {
          for obj in batch.objects {
            if cas_service.xet_has_reconstruction(scope, obj.oid) {
              use_xet = true
              break
            }
          }
        }
      }
      let xet_auth_header : String? = if use_xet {
        match req.headers.get("Authorization") {
          Some(h) => Some(h.to_owned())
          None => None
        }
      } else {
        None
      }
      let items : Array[Json] = []
      for obj in batch.objects {
        if !@cas.valid_oid(obj.oid) || obj.size < 0L {
          items.push({
            "oid": obj.oid,
            "size": obj.size.to_double(),
            "error": { "code": 422, "message": "invalid object oid or size" },
          })
          continue
        }
        if write {
          if use_xet {
            if cas_service.find_object_size(scope.id, obj.oid) is Some(stored) &&
              stored == obj.size {
              items.push({
                "oid": obj.oid,
                "size": obj.size.to_double(),
                "authenticated": true,
              })
            } else {
              let hdrs : Map[String, Json] = Map([])
              if xet_auth_header is Some(h) {
                hdrs["Authorization"] = Json::string(h)
              }
              items.push({
                "oid": obj.oid,
                "size": obj.size.to_double(),
                "authenticated": true,
                "actions": {
                  "upload": {
                    "href": "\{repo_lfs_base}/xet",
                    "header": Json::object(hdrs),
                    "expires_in": 900,
                  },
                },
              })
            }
            continue
          }
          let plan_result = Ok(
            cas_service.plan_upload(scope, actor, {
              oid: obj.oid,
              size: obj.size,
            }),
          ) catch {
            @domain.BadRequest(message~) => Err((422, message))
            @domain.Forbidden(message~) => Err((403, message))
            _ => Err((500, "failed to plan upload"))
          }
          match plan_result {
            Err((code, message)) =>
              items.push({
                "oid": obj.oid,
                "size": obj.size.to_double(),
                "error": { "code": code, "message": message },
              })
            Ok(plan) =>
              if plan.already_present {
                items.push({
                  "oid": plan.oid,
                  "size": plan.size.to_double(),
                  "authenticated": true,
                })
              } else {
                let tok = plan.session_token.unwrap()
                let upload_action : Json = match plan.presigned_put {
                  Some(pre) => {
                    let hdrs : Map[String, Json] = Map([])
                    for k, v in pre.headers {
                      hdrs[k] = Json::string(v)
                    }
                    {
                      "href": pre.url,
                      "header": Json::object(hdrs),
                      "expires_in": pre.expires_in,
                    }
                  }
                  None =>
                    {
                      "href": "\{origin}/-/lfs/transfer/\{tok}",
                      "header": { "Content-Type": "application/octet-stream" },
                      "expires_in": plan.expires_in,
                    }
                }
                let verify_action : Json = {
                  "href": "\{repo_lfs_base}/objects/verify",
                  "header": {
                    "Authorization": "Bearer \{tok}",
                    "Accept": lfs_media_type,
                    "Content-Type": lfs_media_type,
                  },
                  "expires_in": plan.expires_in,
                }
                items.push({
                  "oid": plan.oid,
                  "size": plan.size.to_double(),
                  "authenticated": true,
                  "actions": {
                    "upload": upload_action,
                    "verify": verify_action,
                  },
                })
              }
          }
        } else {
          if use_xet {
            match cas_service.find_object_size(scope.id, obj.oid) {
              None =>
                items.push({
                  "oid": obj.oid,
                  "size": obj.size.to_double(),
                  "error": { "code": 404, "message": "Object does not exist" },
                })
              Some(stored_size) => {
                let hdrs : Map[String, Json] = Map([])
                if xet_auth_header is Some(h) {
                  hdrs["Authorization"] = Json::string(h)
                }
                items.push({
                  "oid": obj.oid,
                  "size": stored_size.to_double(),
                  "authenticated": true,
                  "actions": {
                    "download": {
                      "href": "\{repo_lfs_base}/xet/reconstruction/\{obj.oid}",
                      "header": Json::object(hdrs),
                      "expires_in": 900,
                    },
                  },
                })
              }
            }
            continue
          }
          match cas_service.plan_download(scope, obj.oid) {
            None =>
              items.push({
                "oid": obj.oid,
                "size": obj.size.to_double(),
                "error": { "code": 404, "message": "Object does not exist" },
              })
            Some(plan) => {
              let download_action : Json = match plan.presigned_get {
                Some(pre) => {
                  let hdrs : Map[String, Json] = Map([])
                  for k, v in pre.headers {
                    hdrs[k] = Json::string(v)
                  }
                  {
                    "href": pre.url,
                    "header": Json::object(hdrs),
                    "expires_in": pre.expires_in,
                  }
                }
                None => {
                  let (dl_tok, ttl) = cas_service.issue_download_token(
                    scope.id,
                    plan.oid,
                    actor_id?=actor.map(u => u.id.0),
                  )
                  {
                    "href": "\{origin}/-/lfs/download/\{dl_tok}",
                    "expires_in": ttl,
                  }
                }
              }
              items.push({
                "oid": plan.oid,
                "size": plan.size.to_double(),
                "authenticated": true,
                "actions": { "download": download_action },
              })
            }
          }
        }
      }
      send_lfs_json(res, 200, {
        "transfer": if use_xet {
          "moonhub-xet"
        } else {
          "basic"
        },
        "hash_algo": "sha256",
        "objects": Json::array(items),
      })
    } catch {
      err => send_lfs_error(res, err)
    }
  })

  // Standard Git LFS Verify action: POST /:owner/:repo[.git]/info/lfs/objects/verify
  ctx.post("/:owner/:repo/info/lfs/objects/verify", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let raw = read_json_body(req, 65536)
      let payload = parse_lfs_verify_request(raw)
      let session_token : String? = match req.headers.get("Authorization") {
        Some(h) if h.has_prefix("Bearer ") &&
          !h[7:].has_prefix("mh_") &&
          !h[7:].has_prefix("mhlfs_") => Some(h[7:].trim().to_owned())
        _ => None
      }
      match session_token {
        Some(tok) =>
          cas_service.verify_upload_by_session(
            repo,
            { oid: payload.oid, size: payload.size, },
            tok,
          )
        None => {
          let auth = parse_lfs_auth(req)
          let (_, scope) = authorize_lfs(
            pool,
            cas_service,
            repo,
            auth,
            write=true,
          )
          cas_service.verify_upload(scope, {
            oid: payload.oid,
            size: payload.size,
          })
        }
      }
      send_lfs_json(res, 200, { "ok": true })
    } catch {
      err => send_lfs_error(res, err)
    }
  })

  // Bounded O(1)-memory streaming FS upload: PUT /-/lfs/transfer/:token and PUT /-/cas/transfer/:token
  let cas_transfer_put : @moonback.Handler = async fn(req, res) {
    try {
      guard writes.try_acquire() else { raise TransferCapacity }
      defer writes.release()
      let token = req.params["token"].to_owned()
      let reader = req.body.reader(no_buffer=true)
      let committed = cas_service.upload_stream(token, async fn() {
        @async.with_timeout(
          60000,
          () => reader.read_some(max_len=65536),
          error=BodyTimedOut,
        )
      })
      send_lfs_json(res, 200, {
        "oid": committed.oid,
        "size": committed.size.to_double(),
      })
    } catch {
      err => send_lfs_error(res, err)
    }
  }
  ctx.add_route(@http.Put, "/-/lfs/transfer/:token", cas_transfer_put)
  ctx.add_route(@http.Put, "/-/cas/transfer/:token", cas_transfer_put)

  // Scoped streaming FS download for generic/org CAS: GET /-/cas/download/:token
  ctx.get("/-/cas/download/:token", async fn(req, res) {
    let mut started = false
    try {
      guard reads.try_acquire() else { raise TransferCapacity }
      defer reads.release()
      let token = req.params["token"].to_owned()
      guard cas_service.verify_scope_download_token(token) is Some(grant) else {
        raise @domain.Unauthorized(message="invalid or expired download token")
      }
      let found = cas_service.with_scoped_object_reader(
        grant.storage_scope,
        grant.oid,
        async fn(size, reader) {
          let writer = res.respond(status=200, headers={
            "Cache-Control": "no-store",
            "Content-Type": "application/octet-stream",
            "Content-Length": size.to_string(),
            "X-Content-Type-Options": "nosniff",
          })
          started = true
          while reader.read() is Some(chunk) {
            writer.write(chunk)
          }
          writer.flush()
        },
      )
      if !found && !started {
        send_lfs_json(res, 404, { "message": "Object does not exist" })
      }
    } catch {
      err => if !started { send_lfs_error(res, err) }
    }
  })

  // Scoped streaming FS download: GET /-/lfs/download/:token
  ctx.get("/-/lfs/download/:token", async fn(req, res) {
    let mut started = false
    try {
      guard reads.try_acquire() else { raise TransferCapacity }
      defer reads.release()
      let token = req.params["token"].to_owned()
      guard cas_service.verify_download_token(token) is Some(grant) else {
        raise @domain.Unauthorized(message="invalid or expired download token")
      }
      let found = cas_service.with_object_reader(
        grant.repository_id,
        grant.oid,
        async fn(size, reader) {
          let writer = res.respond(status=200, headers={
            "Cache-Control": "no-store",
            "Content-Type": "application/octet-stream",
            "Content-Length": size.to_string(),
          })
          started = true
          while reader.read() is Some(chunk) {
            writer.write(chunk)
          }
          writer.flush()
        },
      )
      if !found && !started {
        send_lfs_json(res, 404, { "message": "Object does not exist" })
      }
    } catch {
      err => if !started { send_lfs_error(res, err) }
    }
  })

  // Generic CAS missing check (RFC 0008 §3.2.4, for RFC 0003 Pages & RFC 0006):
  ctx.post("/:owner/:repo/info/cas/missing", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let auth = parse_lfs_auth(req)
      let (_, scope) = authorize_lfs(pool, cas_service, repo, auth, write=false)
      let raw = read_json_body(req, 1048576)
      let input = parse_cas_missing_request(raw)
      let missing = cas_service.missing_oids(scope, input.oids)
      send_lfs_json(
        res,
        200,
        { "missing": Json::array(missing.map(Json::string)) },
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // Generic CAS immutable directory manifest save:
  ctx.post("/:owner/:repo/info/cas/manifests", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let auth = parse_lfs_auth(req)
      let (_, scope) = authorize_lfs(pool, cas_service, repo, auth, write=true)
      let raw = read_json_body(req, 4194304)
      let input = parse_cas_put_manifest_request(raw)
      let stored = cas_service.put_manifest(scope, input.entries)
      send_lfs_json(
        res,
        201,
        {
          "manifest_oid": stored.manifest_oid,
          "entry_count": stored.entry_count.to_double(),
          "total_bytes": stored.total_bytes.to_double(),
        },
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  // Generic CAS immutable directory manifest fetch:
  ctx.get("/:owner/:repo/info/cas/manifests/:oid", async fn(req, res) {
    try {
      let repo = parse_lfs_repo(req)
      let auth = parse_lfs_auth(req)
      let (_, scope) = authorize_lfs(pool, cas_service, repo, auth, write=false)
      let manifest_oid = req.params["oid"].to_owned()
      guard cas_service.get_manifest(scope, manifest_oid) is Some(stored) else {
        raise @domain.NotFound(message="manifest not found")
      }
      send_lfs_json(
        res,
        200,
        ToJson::to_json(stored.manifest),
        media_type="application/json",
      )
    } catch {
      err => send_lfs_error(res, err, media_type="application/json")
    }
  })

  install_xet_routes(ctx, pool, cas_service, configured_origin, reads, writes)
}
