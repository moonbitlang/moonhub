///|
fn render_ssh_import_setup(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  team : @identity.TeamSummary,
  status : @repository.NamespaceSshImportStatus,
  csrf : String,
  source_url~ : String = "",
  notice~ : String? = None,
  error~ : String? = None,
) -> @moonback.Html {
  let base = "/\{team.name_key}/-/repositories/import/setup"
  @web_ui.layout(
    "SSH import setup",
    assets,
    Html(b => {
      b <+
        "<section class=\"ssh-settings\"><nav class=\"ssh-settings-back\" aria-label=\"\{@web_ui.namespace_back_label(team)}\"><a href=\"/\{team.name_key}/-/repositories/import\">Back to SSH import</a></nav><h1>SSH import setup</h1>"
      if notice is Some(msg) {
        b <+ "<p class=\"settings-notice\" role=\"status\">\{msg}</p>"
      }
      if error is Some(msg) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{msg}</p>"
      }
      b <+
        "<p class=\"muted\">Configure a dedicated read-only SSH identity and trusted source hosts for <strong>\{team.name_key}</strong>. Private keys are generated and stored on the server and are never exposed for download.</p>"
      if status.deployment_managed {
        b <+
          "<p class=\"muted\">Deployment-managed SSH import credentials are also installed for this namespace. Enabled self-service credentials take precedence for hosts confirmed below.</p>"
      }
      b <+ "<h2>1. Import identity</h2>"
      match status.public_key {
        None =>
          b <+
            "<p>No self-service SSH import identity is configured yet.</p><form class=\"form-stack\" method=\"post\" action=\"\{base}/initialize\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><div class=\"form-actions\"><button type=\"submit\">Initialize import identity</button></div></form>"
        Some(pub_key) => {
          let state_label = if status.enabled { "Enabled" } else { "Disabled" }
          b <+
            "<p>Status: <strong>\{state_label}</strong> (key version \{status.key_version.to_string()})</p>"
          b <+
            "<p>Add this public key as a read-only deploy key on the source repository:</p><pre><code>\{pub_key}</code></pre>"
          b <+
            "<div class=\"repository-actions\"><form method=\"post\" action=\"\{base}/rotate\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><button type=\"submit\" class=\"secondary-button\">Rotate import key</button></form>"
          let next_enabled = if status.enabled { "false" } else { "true" }
          let toggle_label = if status.enabled {
            "Disable self-service imports"
          } else {
            "Enable self-service imports"
          }
          b <+
            "<form method=\"post\" action=\"\{base}/toggle\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"enabled\" value=\"\{next_enabled}\"><button type=\"submit\" class=\"secondary-button\">\{toggle_label}</button></form></div>"
        }
      }
      b <+
        "<h2>2. Verify and trust a source host</h2><p class=\"muted\">Scanned host keys are never trusted automatically. Verify the SHA-256 fingerprint against your source Git server before confirming.</p>"
      b <+
        "<form class=\"form-stack\" method=\"post\" action=\"\{base}/scan\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><div class=\"field\"><label for=\"import-scan-url\"><span>Source SSH URL</span></label><input id=\"import-scan-url\" class=\"path\" name=\"source_url\" value=\"\{source_url}\" maxlength=\"2048\" autocomplete=\"off\" spellcheck=\"false\" placeholder=\"git@example.com:org/repo.git\" required></div><div class=\"form-actions\"><button type=\"submit\" class=\"secondary-button\">Scan host key</button></div></form>"
      if status.pending_check is Some(pending) {
        b <+
          "<div class=\"settings-notice\"><h3>Pending host-key confirmation</h3><p>Host: <code>\{pending.host}:\{pending.port.to_string()}</code> (from <code>\{pending.source_url}</code>)</p><ul>"
        for fp in pending.fingerprints {
          b <+ "<li><code>\{fp}</code></li>"
        }
        b <+
          "</ul><form method=\"post\" action=\"\{base}/confirm\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"challenge\" value=\"\{pending.challenge}\"><button type=\"submit\">Confirm host fingerprint</button></form></div>"
      }
      b <+ "<h3>Trusted source hosts</h3>"
      if status.trusted_hosts.is_empty() {
        b <+ "<p class=\"muted\">No trusted source hosts configured yet.</p>"
      } else {
        b <+ "<ul>"
        for host in status.trusted_hosts {
          b <+ "<li><strong>\{host.host}:\{host.port.to_string()}</strong> ("
          for i, fp in host.fingerprints {
            if i > 0 {
              b <+ ", "
            }
            b <+ "<code>\{fp}</code>"
          }
          b <+
            ") <form style=\"display:inline\" method=\"post\" action=\"\{base}/hosts/\{host.id.to_string()}/revoke\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><button type=\"submit\" class=\"danger-button\">Revoke trust</button></form></li>"
        }
        b <+ "</ul>"
      }
      b <+
        "<h2>3. Check source repository access</h2><form class=\"form-stack\" method=\"post\" action=\"\{base}/check\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><div class=\"field\"><label for=\"import-check-url\"><span>Source SSH URL</span></label><input id=\"import-check-url\" class=\"path\" name=\"source_url\" value=\"\{source_url}\" maxlength=\"2048\" autocomplete=\"off\" spellcheck=\"false\" required></div><div class=\"form-actions\"><button type=\"submit\" class=\"secondary-button\">Check connectivity &amp; read access</button><a href=\"/\{team.name_key}/-/repositories/import\">Proceed to import form</a></div></form></section>"
    }),
    current_user=Some(user),
    navigation=@web_ui.namespace_navigation(team, "repositories"),
  )
}

///|
fn register_ssh_import_setup_routes(
  ctx : @moonback.ModuleContext,
  assets : Map[String, String],
  pool : @database.Database,
  root : String,
  config : @repository.RepoImportConfig?,
  mirror_config : @repository.MirrorConfig,
) -> Unit raise {
  let scope_for = (team : @identity.TeamSummary) => {
    "team-ssh-import-setup:\{team.id}"
  }
  let setup_url = (team : @identity.TeamSummary) => {
    "/\{team.name_key}/-/repositories/import/setup"
  }
  ctx.get("/:owner/-/repositories/import/setup", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    let status = @repository.namespace_ssh_import_status(
      pool, actor, team, config,
    )
    let notice = match req.query().get("notice") {
      Some("initialized") => Some("SSH import identity initialized.")
      Some("rotated") =>
        Some(
          "SSH import key rotated. Update the public key on source repositories.",
        )
      Some("enabled") => Some("Self-service SSH imports enabled.")
      Some("disabled") => Some("Self-service SSH imports disabled.")
      Some("scanned") =>
        Some(
          "Host key scanned. Review the fingerprint below and confirm trust.",
        )
      Some("confirmed") =>
        Some("Source host fingerprint confirmed and trusted.")
      Some("revoked") => Some("Source host trust revoked.")
      _ => None
    }
    res.send_html(
      render_ssh_import_setup(
        assets,
        actor,
        team,
        status,
        @web_context.request_form_token(req, scope_for(team)),
        source_url=req.query().get("source_url").unwrap_or(""),
        notice~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/-/repositories/import/setup/initialize", async fn(
    req,
    res,
  ) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    @repository.require_repository_manager(pool, actor, team)
    ignore(@web_context.protected_form(req, scope_for(team)))
    @repository.initialize_namespace_ssh_import(pool, root, actor, team)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{setup_url(team)}?notice=initialized",
      ),
    )
  })
  ctx.post("/:owner/-/repositories/import/setup/rotate", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    @repository.require_repository_manager(pool, actor, team)
    ignore(@web_context.protected_form(req, scope_for(team)))
    @repository.rotate_namespace_ssh_import_key(pool, root, actor, team)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{setup_url(team)}?notice=rotated",
      ),
    )
  })
  ctx.post("/:owner/-/repositories/import/setup/toggle", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    @repository.require_repository_manager(pool, actor, team)
    let form = @web_context.protected_form(req, scope_for(team))
    let enabled = form.get("enabled").unwrap_or("") == "true"
    @repository.set_namespace_ssh_import_enabled(pool, actor, team, enabled)
    let notice = if enabled { "enabled" } else { "disabled" }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{setup_url(team)}?notice=\{notice}",
      ),
    )
  })
  ctx.post("/:owner/-/repositories/import/setup/scan", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    @repository.require_repository_manager(pool, actor, team)
    let form = @web_context.protected_form(req, scope_for(team))
    let source_url = form.get("source_url").unwrap_or("").trim().to_owned()
    try {
      ignore(
        @repository.scan_namespace_ssh_import_host(
          pool, actor, team, source_url, mirror_config,
        ),
      )
      res.send_void(
        status=303,
        headers=@web_context.private_page_headers(
          location="\{setup_url(team)}?notice=scanned",
        ),
      )
    } catch {
      @domain.BadRequest(message~) => {
        let status = @repository.namespace_ssh_import_status(
          pool, actor, team, config,
        )
        res.send_html(
          render_ssh_import_setup(
            assets,
            actor,
            team,
            status,
            @web_context.request_form_token(req, scope_for(team)),
            source_url~,
            error=Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
      }
      err => raise err
    }
  })
  ctx.post("/:owner/-/repositories/import/setup/confirm", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    @repository.require_repository_manager(pool, actor, team)
    let form = @web_context.protected_form(req, scope_for(team))
    let challenge = form.get("challenge").unwrap_or("")
    try {
      ignore(
        @repository.confirm_namespace_ssh_import_host(
          pool, actor, team, challenge,
        ),
      )
      res.send_void(
        status=303,
        headers=@web_context.private_page_headers(
          location="\{setup_url(team)}?notice=confirmed",
        ),
      )
    } catch {
      @domain.BadRequest(message~) => {
        let status = @repository.namespace_ssh_import_status(
          pool, actor, team, config,
        )
        res.send_html(
          render_ssh_import_setup(
            assets,
            actor,
            team,
            status,
            @web_context.request_form_token(req, scope_for(team)),
            error=Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
      }
      err => raise err
    }
  })
  ctx.post("/:owner/-/repositories/import/setup/hosts/:id/revoke", async fn(
    req,
    res,
  ) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    @repository.require_repository_manager(pool, actor, team)
    ignore(@web_context.protected_form(req, scope_for(team)))
    let id_raw = @web_context.required_param(req, "id", "trusted host")
    let host_id = @string.parse_int64(id_raw) catch {
      _ => raise @domain.BadRequest(message="invalid trusted host id")
    }
    @repository.revoke_namespace_ssh_import_host(pool, actor, team, host_id)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{setup_url(team)}?notice=revoked",
      ),
    )
  })
  ctx.post("/:owner/-/repositories/import/setup/check", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_owner_namespace(pool, req)
    @repository.require_repository_manager(pool, actor, team)
    let form = @web_context.protected_form(req, scope_for(team))
    let source_url = form.get("source_url").unwrap_or("").trim().to_owned()
    let status = @repository.namespace_ssh_import_status(
      pool, actor, team, config,
    )
    try {
      let refs = @repository.check_namespace_ssh_import_access(
        pool, root, actor, team, source_url, mirror_config,
      )
      res.send_html(
        render_ssh_import_setup(
          assets,
          actor,
          team,
          status,
          @web_context.request_form_token(req, scope_for(team)),
          source_url~,
          notice=Some(
            "Connectivity and read access verified (\{refs.to_string()} branches/tags visible).",
          ),
        ),
        headers=@web_context.private_page_headers(),
      )
    } catch {
      @domain.BadRequest(message~) =>
        res.send_html(
          render_ssh_import_setup(
            assets,
            actor,
            team,
            status,
            @web_context.request_form_token(req, scope_for(team)),
            source_url~,
            error=Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
      err => raise err
    }
  })
}
