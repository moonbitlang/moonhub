///|
pub fn bearer_access_token(req : @moonback.Request) -> String raise {
  let values = req.headers.get_all("authorization")
  guard values.length() == 1 &&
    values[0].length() <= 80 &&
    values[0].split_once(" ") is Some((scheme, token)) &&
    scheme.to_lower() == "bearer" else {
    raise @domain.Unauthorized(message="bearer access token required")
  }
  token.to_owned()
}

///|
pub let session_cookie_name : String = "moonhub_session"

///|
pub fn parse_form(body : String) -> Map[String, String] {
  let values : Map[String, String] = Map([])
  for parsed = 0 {
    let pair_end = if body[parsed:].find("&") is Some(pair_end) {
      parsed + pair_end
    } else {
      body.length()
    }
    let pair = body[parsed:pair_end]
    if !pair.is_empty() {
      let (name, value) = parse_form_pair(pair)
      values[name] = value
    }
    if pair_end == body.length() {
      break
    } else {
      continue pair_end + 1
    }
  }
  values
}

///|
fn parse_form_pair(pair : StringView) -> (String, String) {
  match pair.split_once("=") {
    Some((name, value)) => (percent_decode(name), percent_decode(value))
    None => (percent_decode(pair), "")
  }
}

///|
pub fn required_form_value(
  form : Map[String, String],
  name : String,
  label : String,
) -> String raise @domain.AppError {
  match form.get(name) {
    Some(value) if !value.is_empty() => value
    _ => raise @domain.BadRequest(message="missing \{label}")
  }
}

///|
pub fn optional_form_value(
  form : Map[String, String],
  name : String,
) -> String? {
  match form.get(name) {
    Some(value) if !value.is_empty() => Some(value)
    _ => None
  }
}

///|
pub fn redirect_headers(location : String) -> @moonback.Headers {
  @moonback.Headers::from({ "location": location })
}

///|
pub fn session_cookie(token : String, secure~ : Bool = false) -> @http.Cookie {
  Cookie(session_cookie_name, token, path="/", secure~, http_only=true, extensions=[
    "SameSite=Lax",
  ])
}

///|
fn clear_session_cookie(secure~ : Bool = false) -> @http.Cookie {
  Cookie(
    session_cookie_name,
    "",
    path="/",
    max_age=0,
    secure~,
    http_only=true,
    extensions=["SameSite=Lax"],
  )
}

///|
pub fn login_headers(
  token : String,
  location : String,
  secure~ : Bool = false,
) -> @moonback.Headers {
  let headers = @moonback.MutHeaders()
  headers.set("location", location)
  headers.add_set_cookie(session_cookie(token, secure~))
  headers.to_immut()
}

///|
pub fn logout_headers(secure~ : Bool = false) -> @moonback.Headers {
  let headers = @moonback.MutHeaders()
  headers.set("location", "/-/login")
  headers.add_set_cookie(clear_session_cookie(secure~))
  headers.to_immut()
}

///|
pub fn current_user_from_request(
  req : @moonback.Request,
) -> @domain.CurrentUser? {
  req.ctx.get_userdata(current_user_key)
}

///|
pub fn current_invitation_from_request(
  req : @moonback.Request,
) -> @identity.InvitationSession? {
  req.ctx.get_userdata(invitation_session_key)
}

///|
pub fn require_current_user(
  req : @moonback.Request,
) -> @domain.CurrentUser raise @domain.AppError {
  guard current_user_from_request(req) is Some(user) else {
    raise @domain.Unauthorized(message="login required")
  }
  user
}

///|
pub fn require_invitation_session(
  req : @moonback.Request,
) -> @identity.InvitationSession raise @domain.AppError {
  guard current_invitation_from_request(req) is Some(session) else {
    raise @domain.Unauthorized(message="invitation login required")
  }
  session
}

///|
extenum @moonback.TypedBox += {
  RequestUser(@domain.CurrentUser)
  RequestInvitationSession(@identity.InvitationSession)
}

///|
let current_user_key : @moonback.TypedKey[@domain.CurrentUser] = TypedKey(
  name="moonhub.current_user",
  box=user => RequestUser(user),
  unbox=err => {
    match err {
      RequestUser(user) => Some(user)
      _ => None
    }
  },
)

///|
let invitation_session_key : @moonback.TypedKey[@identity.InvitationSession] = TypedKey(
  name="moonhub.invitation_session",
  box=session => RequestInvitationSession(session),
  unbox=err => {
    match err {
      RequestInvitationSession(session) => Some(session)
      _ => None
    }
  },
)

///|
pub fn auth_middleware(pool : @database.Database) -> @moonback.Middleware {
  Middleware(next => {
    (req, res) => {
      if req.cookie().get(session_cookie_name) is Some(token) {
        if @identity.lookup_session_user(pool, token) is Some(user) {
          req.ctx.set_userdata(current_user_key, user)
        } else if @identity.lookup_invitation_session(pool, token)
          is Some(session) {
          req.ctx.set_userdata(invitation_session_key, session)
        }
      }
      next(req, res)
    }
  })
}

///|
pub fn require_login_middleware() -> @moonback.Middleware {
  Middleware(next => {
    (req, res) => {
      if req.path == "/-/login" ||
        req.path == "/-/forgot-password" ||
        req.path == "/-/register" ||
        req.path == "/-/register/verify" ||
        req.path == "/-/reset-password" ||
        req.path == "/-/oauth/device/code" ||
        req.path == "/-/oauth/token" ||
        req.path == "/-/oauth/jwks" ||
        req.path == "/-/oauth/.well-known/openid-configuration" ||
        req.path == "/-/oauth/userinfo" ||
        (req.meth is Get && req.path == "/-/oauth/authorize") {
        next(req, res)
      } else if current_invitation_from_request(req) is Some(_) {
        if req.path == "/-/change-password" || req.path == "/-/logout" {
          next(req, res)
        } else {
          res.send_void(
            status=303,
            headers=redirect_headers("/-/change-password"),
          )
        }
      } else if current_user_from_request(req) is Some(_) ||
        anonymous_browser_read(req) {
        next(req, res)
      } else if req.meth is Get && req.path == "/-/device" {
        let target = match
          req
          .query()
          .get("user_code")
          .bind(raw => @identity.normalize_user_code(raw)) {
          Some(code) => "/-/login?next=%2F-%2Fdevice%3Fuser_code%3D\{code}"
          None => "/-/login?next=%2F-%2Fdevice"
        }
        res.send_void(status=303, headers=redirect_headers(target))
      } else {
        res.send_void(status=303, headers=redirect_headers("/-/login"))
      }
    }
  })
}

///|
// Only repository browsing and discovery bypass the login gate. The handlers
// still enforce repository visibility; writes and account/team features do not.
fn anonymous_browser_read(req : @moonback.Request) -> Bool {
  guard req.meth is (Get | Head) else { return false }
  if req.path == "/" {
    return true
  }
  let parts = req.path.split("/").collect()
  match parts {
    ["", owner] if !owner.is_empty() && owner != "-" =>
      req.query().get("tab").unwrap_or("repositories") == "repositories"
    ["", owner, repo, "-", "browse", "refs"] =>
      !owner.is_empty() && owner != "-" && !repo.is_empty() && repo != "-"
    ["", owner, repo, "-", "browse", _, "count" | "history" | "files"] =>
      !owner.is_empty() && owner != "-" && !repo.is_empty() && repo != "-"
    ["", owner, repo, ..] if !owner.is_empty() &&
      owner != "-" &&
      !repo.is_empty() &&
      repo != "-" =>
      parts.length() == 3 ||
      ["tree", "blob", "commits", "commit", "releases"].contains(
        parts[3].to_owned(),
      )
    _ => false
  }
}
