///|
pub async fn invite_and_accept(
  port : Int32,
  pool : @database.Database,
  inviter : @http.Cookie,
  recipient : String,
  team : @identity.TeamSummary,
  role : String,
) -> Unit {
  let csrf = @web_context.form_csrf_token(
    inviter.value,
    "team-invite:\{team.id}",
  )
  let (invited, body) = @http_test.http_post_path_with_cookie(
    port,
    "/\{team.name_key}/-/invitations",
    "csrf_token=\{csrf}&email=\{recipient}&role=\{role}",
    inviter,
  )
  assert_eq(invited.code, 303, msg=body)
  let user = @identity.active_user_by_name(pool, recipient)
  for inv in @identity.pending_team_invitations(pool, user) {
    if inv.team_name_key == team.name_key {
      ignore(@identity.accept_team_invitation(pool, user, inv.id))
      return
    }
  }
  abort("pending invitation not found for \{recipient}")
}

///|
pub async fn post_member(
  port : Int32,
  cookie : @http.Cookie,
  team : @identity.TeamSummary,
  suffix : String,
  scope : String,
  extra~ : String = "",
) -> (@http.Response, String) {
  let csrf = @web_context.form_csrf_token(cookie.value, "\{scope}:\{team.id}")
  let body = if extra == "" {
    "csrf_token=\{csrf}"
  } else {
    "csrf_token=\{csrf}&\{extra}"
  }
  @http_test.http_post_path_with_cookie(
    port,
    "/\{team.name_key}/-/members/\{suffix}",
    body,
    cookie,
  )
}
