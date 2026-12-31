///|
let registration_cookie = "moonhub_registration"

///|
let registration_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let register_limiter = LoginRateLimiter::new(account_limit=5, ip_limit=20)
  let verify_limiter = LoginRateLimiter::new(account_limit=5, ip_limit=20)
  ctx.get("/-/register", async fn(req, res) {
    if @web_context.current_user_from_request(req) is Some(_) {
      res.send_void(
        status=303,
        headers=@web_context.redirect_headers("/-/teams"),
      )
      return
    }
    let (csrf, headers) = anonymous_form_context(
      req, registration_cookie, "register",
    )
    res.send_html(render_registration_start(assets, csrf, "", None), headers~)
  })
  ctx.post("/-/register", async fn(req, res) {
    guard @web_context.current_user_from_request(req) is None else {
      raise @domain.Forbidden(message="sign out to create a new account")
    }
    let (secret, form) = protected_anonymous_form(
      req, registration_cookie, "register",
    )
    let email = form.get("email").unwrap_or("")
    let client_ip = login_client_ip(req)
    let now = @async.now()
    if register_limiter.retry_after_seconds(client_ip, email, now)
      is Some(retry_after) {
      let (csrf, base_headers) = anonymous_form_context(
        req, registration_cookie, "register",
      )
      let headers = base_headers.to_mut()
      headers.set("Retry-After", retry_after.to_string())
      res.send_html(
        render_registration_start(
          assets,
          csrf,
          email,
          Some(login_rate_limit_message(retry_after)),
        ),
        status=429,
        headers=headers.to_immut(),
      )
      return
    }
    register_limiter.record_failure(client_ip, email, now)
    @identity.request_registration_email(
      pool,
      secret,
      form.get("code").unwrap_or(""),
      email,
    ) catch {
      @domain.BadRequest(message~) => {
        let (csrf, headers) = anonymous_form_context(
          req, registration_cookie, "register",
        )
        res.send_html(
          render_registration_start(assets, csrf, email, Some(message)),
          status=400,
          headers~,
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(location="/-/register/verify"),
    )
  })
  ctx.get("/-/register/verify", async fn(req, res) {
    if req.cookie().get(registration_cookie) is Some(secret) &&
      @identity.registration_email(pool, secret) is Some(email) &&
      @web_context.current_user_from_request(req) is None {
      let (csrf, headers) = anonymous_form_context(
        req, registration_cookie, "register",
      )
      res.send_html(
        render_registration_verify(assets, csrf, email, "", "", None),
        headers~,
      )
    } else {
      res.send_void(
        status=303,
        headers=@web_context.private_page_headers(location="/-/register"),
      )
    }
  })
  ctx.post("/-/register/verify", async fn(req, res) {
    guard @web_context.current_user_from_request(req) is None else {
      raise @domain.Forbidden(message="sign out to create a new account")
    }
    let (secret, form) = protected_anonymous_form(
      req, registration_cookie, "register",
    )
    guard @identity.registration_email(pool, secret) is Some(email) else {
      res.send_void(
        status=303,
        headers=@web_context.private_page_headers(location="/-/register"),
      )
      return
    }
    let username = form.get("username").unwrap_or("")
    let display_name = form.get("display_name").unwrap_or("")
    let client_ip = login_client_ip(req)
    let now = @async.now()
    if verify_limiter.retry_after_seconds(client_ip, email, now)
      is Some(retry_after) {
      let (csrf, base_headers) = anonymous_form_context(
        req, registration_cookie, "register",
      )
      let headers = base_headers.to_mut()
      headers.set("Retry-After", retry_after.to_string())
      res.send_html(
        render_registration_verify(
          assets,
          csrf,
          email,
          username,
          display_name,
          Some(login_rate_limit_message(retry_after)),
        ),
        status=429,
        headers=headers.to_immut(),
      )
      return
    }
    let token = @identity.register_user(
      pool,
      secret,
      form.get("verification_code").unwrap_or(""),
      username,
      display_name,
      form.get("password").unwrap_or(""),
    ) catch {
      @domain.BadRequest(message~) => {
        verify_limiter.record_failure(client_ip, email, @async.now())
        let (csrf, headers) = anonymous_form_context(
          req, registration_cookie, "register",
        )
        res.send_html(
          render_registration_verify(
            assets,
            csrf,
            email,
            username,
            display_name,
            Some(message),
          ),
          status=400,
          headers~,
        )
        return
      }
      err => raise err
    }
    verify_limiter.record_success(client_ip, email)
    let headers = @web_context.private_page_headers(location="/-/teams").to_mut()
    headers.add_set_cookie(@web_context.session_cookie(token))
    headers.add_set_cookie(
      @http.Cookie(
        registration_cookie,
        "",
        path="/-/",
        max_age=0,
        http_only=true,
        extensions=["SameSite=Strict"],
      ),
    )
    res.send_void(status=303, headers=headers.to_immut())
  })
})

///|
fn render_registration_start(
  assets : Map[String, String],
  csrf : String,
  email : String,
  error : String?,
) -> @moonback.Html {
  @web_ui.layout(
    "Create an account",
    assets,
    Html(b => {
      b <+
        #|<section class="auth-card"><h1>Create an account</h1>
        #|<p>Enter an invitation code from a site administrator to start registration.</p>
      if error is Some(message) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
      }
      b <+
        $|<form class="form-stack" method="post" action="/-/register">
        $|<input type="hidden" name="csrf_token" value="\{csrf}">
        $|<label class="field" for="registration-code"><span>Invitation code</span><input id="registration-code" name="code" autocomplete="off" autocapitalize="none" spellcheck="false" maxlength="35" required></label>
        $|<label class="field" for="registration-email"><span>Email</span><input id="registration-email" name="email" type="email" autocomplete="email" spellcheck="false" maxlength="254" value="\{email}" required></label>
        $|<p class="form-actions"><button type="submit">Send verification email</button></p></form>
        $|<p><a href="/-/login">Sign in</a></p></section>
    }),
    body_class="auth-main",
  )
}

///|
fn render_registration_verify(
  assets : Map[String, String],
  csrf : String,
  email : String,
  username : String,
  display_name : String,
  error : String?,
) -> @moonback.Html {
  @web_ui.layout(
    "Verify email and create account",
    assets,
    Html(b => {
      b <+
        $|<section class="auth-card"><h1>Verify email and create account</h1>
        $|<p>We sent a verification code to <strong>\{email}</strong>.</p>
      if error is Some(message) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
      }
      b <+
        $|<form class="form-stack" method="post" action="/-/register/verify">
        $|<input type="hidden" name="csrf_token" value="\{csrf}">
        $|<label class="field" for="email-verification-code"><span>Email verification code</span><input id="email-verification-code" name="verification_code" autocomplete="one-time-code" autocapitalize="none" spellcheck="false" maxlength="32" required></label>
        $|<label class="field" for="registration-username"><span>Username</span><input id="registration-username" name="username" autocomplete="username" autocorrect="off" autocapitalize="none" spellcheck="false" maxlength="63" aria-describedby="username-help" value="\{username}" required></label>
        $|<small id="username-help">Use lowercase letters, numbers, hyphens or underscores. Start with a letter or number.</small>
        $|<label class="field" for="registration-display-name"><span>Display name</span><input id="registration-display-name" name="display_name" autocomplete="name" maxlength="120" value="\{display_name}" required></label>
        $|<label class="field" for="registration-password"><span>Password</span><input id="registration-password" name="password" type="password" autocomplete="new-password" minlength="8" maxlength="72" required></label>
        $|<p class="form-actions"><button type="submit">Create account</button></p></form>
        $|<p><a href="/-/register">Change email or request another code</a></p></section>
    }),
    body_class="auth-main",
  )
}
