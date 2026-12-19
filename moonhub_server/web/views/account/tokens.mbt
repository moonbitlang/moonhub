///|
fn token_page(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  tokens : Array[@identity.AccessToken],
  csrf : String,
  created : String?,
  error : String?,
  submitted~ : Map[String, String] = Map([]),
) -> @moonback.Html {
  @web_ui.layout(
    "Access tokens",
    assets,
    Html(b => {
      b <+
        "<h1>Access tokens</h1><p class=\"page-subtitle\">Use access tokens with Git over HTTPS, the Moonhub CLI, and scripts.</p>"
      if error is Some(error) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{error}</p>"
      }
      if created is Some(token) {
        b <+
          "<section class=\"settings-notice\" aria-label=\"New access token\"><h2>Copy your token now</h2><p>This token is shown once. Store it in a private file for CLI login.</p><label class=\"field\"><span>Token</span><input value=\"\{token}\" readonly autocomplete=\"off\" spellcheck=\"false\"></label></section>"
      }
      b <+ "<ul class=\"mr-list\">"
      for token in tokens {
        b <+
          "<li><strong>\{token.name}</strong><p class=\"muted\">\{token_permission_summary(token.permission)} · expires \{@web_ui.timestamp(token.expires_at)} · \{if token.revoked_at is Some(_) { "Revoked" } else { "Not revoked" }}</p>"
        if token.revoked_at is None {
          b <+
            "<form method=\"post\" action=\"/-/settings/tokens/\{token.id.to_string()}/revoke\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><button class=\"danger-button secondary-button\" type=\"submit\">Revoke \{token.name}</button></form>"
        }
        b <+ "</li>"
      }
      if tokens.is_empty() {
        b <+ "<li class=\"muted\">No access tokens.</li>"
      }
      b <+
        "</ul><form class=\"form-stack mr-form token-create-form\" method=\"post\" action=\"/-/settings/tokens\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><label class=\"field\"><span>Name</span><input name=\"name\" value=\"\{submitted.get("name").unwrap_or("")}\" required maxlength=\"100\"></label><fieldset class=\"token-permissions\"><legend>Permissions</legend><p class=\"muted\">Choose the access this token needs. Repository access follows your account’s existing permissions.</p><div class=\"token-permission-groups\">"
      render_token_permission_group(
        b,
        "Repository",
        [
          (Read, "Read access", "Browse repositories, discussions and CI runs."),
          (
            Write,
            "Collaboration writes",
            "Create and update issues, pull requests and discussions.",
          ),
          (
            Execute,
            "Run CI",
            "Start, rerun and cancel CI runs. Includes read and collaboration access.",
          ),
          (
            Merge,
            "Merge pull requests",
            "Merge pull requests. Includes read and collaboration access.",
          ),
        ],
        submitted,
      )
      render_token_permission_group(
        b,
        "Account",
        [(Ssh, "SSH keys", "Read account data and manage SSH keys.")],
        submitted,
      )
      render_token_permission_group(
        b,
        "Git over HTTPS",
        [(GitWrite, "Push over HTTPS", "Read and push repository contents.")],
        submitted,
      )
      b <+
        "</div></fieldset><label class=\"field\"><span>Expires in days</span><input type=\"number\" name=\"days\" min=\"1\" max=\"365\" value=\"\{submitted.get("days").unwrap_or("30")}\" required></label><div><button type=\"submit\">Create token</button></div></form>"
    }),
    current_user=Some(actor),
    navigation=@web_ui.AccountNavigation("tokens"),
  )
}

///|
async fn render_token_permission_group(
  b : @moonback.HtmlBuilder,
  title : String,
  permissions : Array[(@identity.Permission, String, String)],
  submitted : Map[String, String],
) -> Unit {
  b <+ "<section class=\"token-permission-group\"><h3>\{title}</h3>"
  for (permission, label, detail) in permissions {
    let field = "permission_" + permission.key().replace_all(old=":", new="_")
    b <+
      "<label class=\"token-permission-option\"><input type=\"checkbox\" name=\"\{field}\" value=\"on\""
    if (submitted.is_empty() && permission is Read) ||
      submitted.get(field) is Some("on") {
      b <+ " checked"
    }
    b <+
      "><span><strong>\{label}</strong><small>\{detail}</small></span></label>"
  }
  b <+ "</section>"
}

///|
fn token_permission_summary(permission : @identity.TokenPermissions?) -> String {
  guard permission is Some(permission) else { return "Invalid permissions" }
  permission
  .selected()
  .map(value => {
    match value {
      Read => "Repository read access"
      Write => "Collaboration writes"
      Execute => "CI execution"
      Merge => "Merge pull requests"
      Ssh => "SSH keys"
      GitWrite => "Git HTTPS push"
    }
  })
  .join(", ")
}

///|
pub let tokens_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let assets = ctx.require(@web_context.asset_paths_key)
  ctx.get("/-/settings/tokens", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    res.send_html(
      token_page(
        assets,
        actor,
        @identity.access_tokens(pool, actor),
        @web_context.request_form_token(req, "access-tokens"),
        None,
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/-/settings/tokens", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let form = @web_context.protected_form(req, "access-tokens")
    let permissions = @identity.Permission::ordered()
      .map(value => value.key())
      .filter(permission => {
        let field = "permission_" + permission.replace_all(old=":", new="_")
        form.get(field) is Some("on")
      })
      .join(",")
    let result = @identity.create_access_token(
      pool,
      actor,
      form.get("name").unwrap_or(""),
      permissions,
      @string.parse_int(form.get("days").unwrap_or("")) catch {
        _ => raise @domain.BadRequest(message="invalid expiry")
      },
    ) catch {
      @domain.BadRequest(message~) => {
        res.send_html(
          token_page(
            assets,
            actor,
            @identity.access_tokens(pool, actor),
            @web_context.request_form_token(req, "access-tokens"),
            None,
            Some(message),
            submitted=form,
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_html(
      token_page(
        assets,
        actor,
        @identity.access_tokens(pool, actor),
        @web_context.request_form_token(req, "access-tokens"),
        Some(result),
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/-/settings/tokens/:id/revoke", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    ignore(@web_context.protected_form(req, "access-tokens"))
    @identity.revoke_access_token(
      pool,
      actor,
      @web_context.positive_resource_number(
        @web_context.required_param(req, "id", "token"),
      ),
    )
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(location="/-/settings/tokens"),
    )
  })
})
