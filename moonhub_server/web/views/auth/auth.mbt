///|

///|
fn safe_login_next(raw : String?) -> String? {
  guard raw is Some(value) else { return None }
  if value == "/-/device" {
    return Some("/-/device")
  }
  if value.strip_prefix("/-/device?user_code=") is Some(code) {
    return @identity.normalize_user_code(code.to_owned()).map(normalized => {
      "/-/device?user_code=\{normalized}"
    })
  }
  if value.has_prefix("/-/oauth/authorize?") &&
    value.length() <= 1024 &&
    value.iter().all(ch => ch.to_int() > 32 && ch.to_int() < 127) {
    return Some(value)
  }
  None
}

///|
pub let auth_module : @moonback.Module = Module(ctx => {
  ctx.use_(password_recovery_module)
  ctx.use_(registration_module)
  ctx.use_(device_code_module)
  let asset_path_map = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let login_limiter = LoginRateLimiter::new()
  ctx.get("/-/login", async fn(req, res) {
    let next = safe_login_next(req.query().get("next"))
    if @web_context.current_user_from_request(req) is Some(_) {
      res.send_void(
        status=303,
        headers=@web_context.redirect_headers(next.unwrap_or("/")),
      )
    } else if @web_context.current_invitation_from_request(req) is Some(_) {
      res.send_void(
        status=303,
        headers=@web_context.redirect_headers("/-/change-password"),
      )
    } else {
      res.send_html(render_login(asset_path_map, None, next~))
    }
  })
  ctx.post("/-/login", async fn(req, res) {
    let form = @web_context.read_form(req)
    let next = safe_login_next(form.get("next"))
    let identifier = @web_context.required_form_value(
        form, "name_key", "username or email",
      )
      .trim()
      .to_owned()
    let password = @web_context.required_form_value(
      form, "password", "password",
    )
    let client_ip = login_client_ip(req)
    let now = @async.now()
    if login_limiter.retry_after_seconds(client_ip, identifier, now)
      is Some(retry_after) {
      res.send_html(
        render_login(
          asset_path_map,
          Some(login_rate_limit_message(retry_after)),
          identifier~,
          next~,
        ),
        status=429,
        headers=login_rate_limit_headers(retry_after),
      )
      return
    }
    if @identity.authenticate_user(pool, identifier, password) is Some(login) {
      login_limiter.record_success(client_ip, identifier)
      let location = if login.invitation is Some(_) {
        "/-/change-password"
      } else {
        next.unwrap_or("/")
      }
      res.send_void(
        status=303,
        headers=@web_context.login_headers(login.token, location),
      )
    } else {
      login_limiter.record_failure(client_ip, identifier, @async.now())
      res.send_html(
        render_login(
          asset_path_map,
          Some("Invalid username, email, or password."),
          identifier~,
          next~,
        ),
        status=401,
      )
    }
  })
  ctx.get("/-/change-password", async fn(req, res) {
    if @web_context.current_user_from_request(req) is Some(user) {
      res.send_html(render_change_password(asset_path_map, user, None, false))
    } else {
      let invitation = @web_context.require_invitation_session(req)
      res.send_html(
        render_invitation_password(asset_path_map, invitation, None),
      )
    }
  })
  ctx.post("/-/change-password", async fn(req, res) {
    let form = @web_context.read_form(req)
    let new_password = @web_context.required_form_value(
      form, "new_password", "new password",
    )
    let confirm_password = @web_context.required_form_value(
      form, "confirm_password", "password confirmation",
    )
    if new_password != confirm_password {
      render_password_error(
        pool, req, res, asset_path_map, "new passwords do not match",
      )
    } else if new_password.length() < 8 {
      render_password_error(
        pool, req, res, asset_path_map, "new password must be at least 8 characters",
      )
    } else if @web_context.current_invitation_from_request(req)
      is Some(invitation_session) {
      let result = @identity.accept_invitation(
        pool,
        invitation_session,
        new_password,
        registration_code=form.get("registration_code").unwrap_or(""),
      ) catch {
        @domain.BadRequest(message~) => {
          res.send_html(
            render_invitation_password(
              asset_path_map,
              invitation_session,
              Some(message),
            ),
            status=400,
            headers=@web_context.private_page_headers(),
          )
          return
        }
        err => raise err
      }
      if result is Some(login) {
        res.send_void(
          status=303,
          headers=@web_context.login_headers(login.token, "/"),
        )
      } else {
        res.send_html(
          render_invitation_password(
            asset_path_map,
            invitation_session,
            Some("invitation is no longer valid"),
          ),
          status=400,
        )
      }
    } else {
      raise @domain.BadRequest(
        message="password change is only required for invitations",
      )
    }
  })
  ctx.post("/-/logout", async fn(req, res) {
    if req.cookie().get(@web_context.session_cookie_name) is Some(token) {
      @identity.revoke_session(pool, token)
    }
    res.send_void(status=303, headers=@web_context.logout_headers())
  })
})

///|
async fn render_password_error(
  pool : @database.Database,
  req : @moonback.Request,
  res : @moonback.Responder,
  asset_path_map : Map[String, String],
  message : String,
) -> Unit {
  let _ = pool
  if @web_context.current_invitation_from_request(req) is Some(invitation) {
    res.send_html(
      render_invitation_password(asset_path_map, invitation, Some(message)),
      status=400,
    )
  } else {
    raise @domain.BadRequest(message~)
  }
}
