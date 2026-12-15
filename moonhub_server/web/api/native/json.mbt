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
  @common.authorization_token(
    req,
    ["bearer"],
    "bearer access token required",
    max_header=80,
  ).unwrap_or_else(() => {
    raise @domain.Unauthorized(message="bearer access token required")
  })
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
  let fields = @common.json_body(
    req,
    allowed,
    on_read?=req.ctx.get_userdata(@web_context.body_read_observer),
    body_limit=if images is Some(_) {
      @attachments.maximum_body_bytes
    } else {
      body_limit
    },
  )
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
