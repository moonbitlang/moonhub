///|
fn cas_request_origin(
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
fn parse_cas_int64(value : Json) -> Int64 raise {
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
async fn read_cas_json_object(req : @moonback.Request) -> Map[String, Json] {
  let raw = @web_context.read_bounded_body(req, 65536)
  let text = @utf8.decode(raw) catch {
    _ => raise @domain.BadRequest(message="invalid UTF-8 JSON body")
  }
  let parsed = @json.parse(text) catch {
    _ => raise @domain.BadRequest(message="invalid JSON body")
  }
  guard parsed is Object(obj) else {
    raise @domain.BadRequest(message="JSON object body required")
  }
  obj
}

///|
async fn authorize_org_cas(
  pool : @database.Database,
  req : @moonback.Request,
  write~ : Bool,
) -> (@domain.CurrentUser, @identity.TeamSummary, Int64, String) {
  let actor = @identity.authenticate_cas_access_token(
    pool,
    api_bearer_token(req),
    write~,
  )
  let org = require_org_team(pool, req)
  @identity.require_team_member_access(pool, actor, org)
  let service = @web_context.required_param(req, "service", "CAS service")
  guard @cas.valid_cas_service_name(service) else {
    raise @domain.BadRequest(message="invalid CAS service name")
  }
  (actor, org, org.organization_id.unwrap_or(org.id), service)
}

///|
let orgs_cas_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let cas_service = ctx
    .resolve(@web_context.cas_service_key)
    .unwrap_or_else(() => @cas.Service::new(pool, root))
  let configured_origin = ctx
    .config()
    .get_custom(@web_context.git_https_origin_key)
    .unwrap_or(None)

  ctx.post(
    "/orgs/:org/cas/:service/uploads",
    api_handler(req => {
      let (actor, org, org_id, service) = authorize_org_cas(
        pool,
        req,
        write=true,
      )
      let obj = read_cas_json_object(req)
      guard obj.get("oid") is Some(String(oid)) &&
        obj.get("size") is Some(raw_size) else {
        raise @domain.BadRequest(message="oid and size are required")
      }
      let size = parse_cas_int64(raw_size)
      let plan = cas_service.plan_org_upload(org_id, service, Some(actor), {
        oid,
        size,
      })
      let origin = cas_request_origin(req, configured_origin)
      if plan.already_present {
        Json::object({
          "oid": Json::string(plan.oid),
          "size": Json::number(plan.size.to_double()),
          "already_present": Json::boolean(true),
          "expires_in": Json::number(plan.expires_in.to_double()),
        })
      } else {
        let tok = plan.session_token.unwrap()
        let upload_json : Json = match plan.presigned_put {
          Some(pre) => {
            let hdrs : Map[String, Json] = Map([])
            for k, v in pre.headers {
              hdrs[k] = Json::string(v)
            }
            {
              "href": pre.url,
              "method": "PUT",
              "headers": Json::object(hdrs),
              "expires_in": pre.expires_in,
            }
          }
          None =>
            {
              "href": "\{origin}/-/cas/transfer/\{tok}",
              "method": "PUT",
              "headers": { "Content-Type": "application/octet-stream" },
              "expires_in": plan.expires_in,
            }
        }
        let verify_json : Json = {
          "href": "\{origin}/-/api/v1/orgs/\{org.name_key}/cas/\{service}/verify",
          "token": tok,
        }
        Json::object({
          "oid": Json::string(plan.oid),
          "size": Json::number(plan.size.to_double()),
          "already_present": Json::boolean(false),
          "expires_in": Json::number(plan.expires_in.to_double()),
          "upload": upload_json,
          "verify": verify_json,
        })
      }
    }),
  )

  ctx.post(
    "/orgs/:org/cas/:service/verify",
    api_handler(req => {
      let (_, _, org_id, service) = authorize_org_cas(pool, req, write=true)
      let obj = read_cas_json_object(req)
      guard obj.get("oid") is Some(String(oid)) &&
        obj.get("size") is Some(raw_size) else {
        raise @domain.BadRequest(message="oid and size are required")
      }
      let size = parse_cas_int64(raw_size)
      let token = match obj.get("token") {
        Some(String(tok)) if !tok.is_empty() => Some(tok)
        _ => None
      }
      cas_service.verify_org_upload(org_id, service, { oid, size, }, token?)
      Json::object({
        "ok": Json::boolean(true),
        "oid": Json::string(oid),
        "size": Json::number(size.to_double()),
      })
    }),
  )

  ctx.post(
    "/orgs/:org/cas/:service/downloads",
    api_handler(req => {
      let (actor, _, org_id, service) = authorize_org_cas(
        pool,
        req,
        write=false,
      )
      let obj = read_cas_json_object(req)
      guard obj.get("oid") is Some(String(oid)) else {
        raise @domain.BadRequest(message="oid is required")
      }
      guard cas_service.plan_org_download(org_id, service, oid) is Some(plan) else {
        raise @domain.NotFound(message="CAS object not found")
      }
      let origin = cas_request_origin(req, configured_origin)
      let download_json : Json = match plan.presigned_get {
        Some(pre) => {
          let hdrs : Map[String, Json] = Map([])
          for k, v in pre.headers {
            hdrs[k] = Json::string(v)
          }
          {
            "href": pre.url,
            "headers": Json::object(hdrs),
            "expires_in": pre.expires_in,
          }
        }
        None => {
          let (dl_tok, ttl) = cas_service.issue_scope_download_token(
            @cas.org_storage_scope(org_id, service),
            plan.oid,
            actor_id=actor.id.0,
          )
          {
            "href": "\{origin}/-/cas/download/\{dl_tok}",
            "headers": {},
            "expires_in": ttl,
          }
        }
      }
      Json::object({
        "oid": Json::string(plan.oid),
        "size": Json::number(plan.size.to_double()),
        "download": download_json,
      })
    }),
  )

  ctx.get("/orgs/:org/cas/:service/objects/:oid", (req, res) => {
    let mut started = false
    try {
      let (_, _, org_id, service) = authorize_org_cas(pool, req, write=false)
      let oid = @web_context.required_param(req, "oid", "object ID")
      let found = cas_service.with_org_object_reader(org_id, service, oid, async fn(
        size,
        reader,
      ) {
        let writer = res.respond(status=200, headers={
          "Cache-Control": "private, no-store",
          "Content-Type": "application/octet-stream",
          "Content-Length": size.to_string(),
          "X-Content-Type-Options": "nosniff",
        })
        started = true
        while reader.read() is Some(chunk) {
          writer.write(chunk)
        }
        writer.flush()
      })
      if !found && !started {
        let (status, json) = api_error(
          @domain.NotFound(message="CAS object not found"),
        )
        res.send_json(json, status~, headers={
          "Cache-Control": "no-store",
          "Connection": "close",
        })
      }
    } catch {
      err =>
        if !started {
          let (status, json) = api_error(err)
          res.send_json(json, status~, headers={
            "Cache-Control": "no-store",
            "Connection": "close",
          })
        }
    }
  })

  ctx.add_route(
    Delete,
    "/orgs/:org/cas/:service/objects/:oid",
    api_handler(req => {
      let (_, _, org_id, service) = authorize_org_cas(pool, req, write=true)
      let oid = @web_context.required_param(req, "oid", "object ID")
      let deleted = cas_service.delete_org_object(org_id, service, oid)
      Json::object({
        "ok": Json::boolean(true),
        "deleted": Json::boolean(deleted),
      })
    }),
  )
})
