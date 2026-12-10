///|
fn api_handler(
  handler : async (@moonback.Request) -> Json,
) -> @moonback.Handler {
  (req, res) => {
    let (status, json) = (200, handler(req)) catch { err => api_error(err) }
    let headers = { "Cache-Control": "no-store", "Connection": "close" }
    if status == 503 {
      headers["Retry-After"] = "2"
    }
    res.send_json(json, status~, headers~)
  }
}

///|
async fn api_actor(
  pool : @database.Database,
  req : @moonback.Request,
  permission : String,
) -> @domain.CurrentUser {
  @identity.authenticate_access_token(pool, api_bearer_token(req), permission)
}

///|
async fn repository_api_token(
  pool : @database.Database,
  req : @moonback.Request,
  required : String,
) -> (@domain.CurrentUser, @domain.RepoId, Int64?) {
  let repo = @web_context.repo_param(req)
  let (actor, bound) = @identity.authenticate_repository_token(
    pool,
    api_bearer_token(req),
    required,
    repo,
  )
  (actor, repo, bound)
}

///|
async fn repository_api_actor(
  pool : @database.Database,
  req : @moonback.Request,
  required : String,
) -> (@domain.CurrentUser, @repository.RepositoryScope, Int64?) {
  let (actor, repo, bound) = repository_api_token(pool, req, required)
  let scope = @repository.repository_scope(pool, actor, repo)
  guard bound is None || bound == Some(scope.id) else {
    raise @domain.NotFound(message="repository not found or access denied")
  }
  (actor, scope, bound)
}

///|
fn api_bearer_token(req : @moonback.Request) -> String raise {
  guard req.headers.get("Sec-Fetch-Site") != Some("cross-site") else {
    raise @domain.Forbidden(message="cross-site request rejected")
  }
  @web_context.bearer_access_token(req)
}

///|
async fn api_body(
  req : @moonback.Request,
  allowed : Array[String],
  body_limit~ : Int32 = 65536,
  images? : (
    @database.Database,
    String,
    @repository.RepositoryScope,
    @domain.CurrentUser,
  ),
) -> Map[String, Json] {
  let mime = req.headers
    .get("content-type")
    .unwrap_or("")
    .split(";")
    .next()
    .unwrap_or("")
  guard mime.trim().to_lower() == "application/json" else {
    raise @domain.BadRequest(message="application/json required")
  }
  let bytes : Array[Byte] = []
  let reader = req.body.reader()
  @async.with_timeout(
    10000,
    () => {
      while reader.read_some(max_len=4096) is Some(chunk) {
        guard bytes.length() + chunk.length() <=
          (if images is Some(_) {
            @attachments.maximum_body_bytes
          } else {
            body_limit
          }) else {
          raise @domain.BadRequest(message="request body is too large")
        }
        for byte in chunk {
          bytes.push(byte)
        }
      }
    },
    error=@domain.BadRequest(message="request body timed out"),
  )
  let json = @json.parse(@utf8.decode(Bytes::from_array(bytes))) catch {
    _ => raise @domain.BadRequest(message="invalid UTF-8 JSON body")
  }
  guard json is Object(fields) else {
    raise @domain.BadRequest(message="JSON object required")
  }
  for key, _ in fields {
    guard allowed.contains(key) else {
      raise @domain.BadRequest(message="unsupported request field: \{key}")
    }
  }
  if images is Some((pool, root, scope, actor)) {
    for key in ["description", "body"] {
      if fields.get(key) is Some(String(value)) {
        fields[key] = Json(
          @attachments.prepare_markdown(pool, root, scope, actor, value),
        )
      }
    }
  }
  fields
}

///|
fn field(
  fields : Map[String, Json],
  key : String,
  fallback? : String,
) -> String raise {
  match fields.get(key) {
    Some(String(value)) => value
    None if fallback is Some(value) => value
    _ => raise @domain.BadRequest(message="string field required: \{key}")
  }
}

///|
fn number(value : String, zero~ : Bool = false) -> Int64 raise {
  guard !value.is_empty() &&
    value.length() <= 19 &&
    value.iter().all(ch => ch.is_ascii_digit()) &&
    (value == "0" || !value.has_prefix("0")) else {
    raise @domain.BadRequest(message="canonical decimal number required")
  }
  let parsed = @string.parse_int64(value) catch {
    _ => raise @domain.BadRequest(message="invalid number")
  }
  guard parsed > 0L || (zero && parsed == 0L) else {
    raise @domain.BadRequest(message="positive number required")
  }
  parsed
}

///|
fn page(req : @moonback.Request) -> Int64 raise {
  let page = number(req.query().get("page").unwrap_or("1"))
  guard page <= 100000L else {
    raise @domain.BadRequest(message="invalid page")
  }
  page
}

///|
fn api_error(err : Error) -> (Int32, Json) {
  let (status, code, message) = if err is @releases.Conflict(message) {
    (409, "conflict", message)
  } else {
    @web_context.client_error(err).unwrap_or(
      (500, "internal_error", @domain.internal_error_message),
    )
  }
  (status, { "error": { "code": code, "message": message } })
}
