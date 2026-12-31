///|
fn[T : ToJson] api_handler(
  handler : async (@moonback.Request) -> T,
) -> @moonback.Handler {
  (req, res) => {
    let (status, json) = (200, ToJson::to_json(handler(req))) catch {
      err => api_error(err)
    }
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
) -> (@domain.CurrentUser, @domain.RepoId, @domain.RepositoryId?) {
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
) -> (@domain.CurrentUser, @repository.RepositoryScope, @domain.RepositoryId?) {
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
fn api_error(err : Error) -> (Int32, Json) {
  let (status, code, message) = if err is @releases.Conflict(message) {
    (409, "conflict", message)
  } else if err is @commands.MergeConflict(code~, message~) {
    (409, code, message)
  } else {
    @web_context.client_error(err).unwrap_or(
      (500, "internal_error", @domain.internal_error_message),
    )
  }
  (status, ToJson::to_json(@v1.ErrorResponse::{ error: { code, message, }, }))
}

///|
async fn[T : @v1.WriteRequest] read_request(
  req : @moonback.Request,
  body_limit~ : Int32 = 65536,
  allow_empty~ : Bool = false,
  reject_code_version~ : Bool = false,
) -> T {
  let fields = @common.json_body(
    req,
    if reject_code_version {
      ["version", ..T::fields()]
    } else {
      T::fields()
    },
    body_limit~,
    allow_empty~,
    on_read?=req.ctx.get_userdata(@web_context.body_read_observer),
  )
  if reject_code_version && fields.contains("version") {
    raise @domain.BadRequest(
      message="Upgrade your client. Pull request writes no longer accept a code version.",
    )
  }
  @v1.decode_request(Json::object(fields)) catch {
    _ => raise @domain.BadRequest(message="invalid request body")
  }
}
