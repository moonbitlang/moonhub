///|
pub let org_settings_module : @moonback.Module = Module(ctx => {
  let asset_path_map = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let policy = ctx.require(@web_context.webhook_policy_key)
  async fn respond_settings_action(
    req : @moonback.Request,
    res : @moonback.Responder,
    actor : @domain.CurrentUser,
    team : @identity.TeamSummary,
    action : async () -> String,
  ) -> Unit {
    let result = Ok(action()) catch {
      @domain.BadRequest(message~) => Err((400, message))
      @runtime.Conflict(message) => Err((409, message))
      err => raise err
    }
    match result {
      Ok(location) =>
        res.send_void(
          status=303,
          headers=@web_context.private_page_headers(location~),
        )
      Err((status, message)) => {
        let actor_role = @identity.team_role(pool, actor, team.id)
        let can_manage = actor.is_site_admin ||
          actor_role is Some("owner" | "admin")
        let org_secrets = @runtime.list_team_secrets(pool, actor, team)
        let org_webhooks = @webhooks.list_org_hooks(pool, actor, team)
        res.send_html(
          render_team_detail(
            asset_path_map,
            req,
            actor,
            team,
            [],
            @identity.list_invitations(pool, team),
            member_count=Some(@identity.count_team_members(pool, team)),
            repositories=@repository.team_repositories(pool, team),
            can_manage~,
            actor_role~,
            active_tab="settings",
            org_secrets~,
            org_webhooks~,
            settings_error=Some(message),
          ),
          status~,
          headers=@web_context.private_page_headers(),
        )
      }
    }
  }
  ctx.post("/:owner/-/settings/profile", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(
      req,
      "org-settings-profile:\{team.id}",
    )
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_settings_action(req, res, actor, team, () => {
      let display_name = form.get("display_name").unwrap_or("")
      let default_repo_permission = form
        .get("default_repo_permission")
        .unwrap_or(team.default_repo_permission)
      let updated = @identity.update_org_settings(
        pool, actor, team, display_name, default_repo_permission,
      )
      let name_changed = updated.display_name != team.display_name
      let perm_changed = updated.default_repo_permission !=
        team.default_repo_permission
      let notice = match (name_changed, perm_changed) {
        (true, true) => "settings-updated"
        (false, true) => "permission-updated"
        (true, false) => "profile-updated"
        (false, false) => "settings-saved"
      }
      "/\{team.name_key}?tab=settings&notice=\{notice}"
    })
  })
  ctx.post("/:owner/-/settings/secrets", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(
      req,
      "org-settings-secrets:\{team.id}",
    )
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_settings_action(req, res, actor, team, () => {
      let name = form.get("name").unwrap_or("").trim().to_owned()
      let raw_value = form.get("value").unwrap_or("")
      let value : String? = if raw_value.is_empty() {
        None
      } else {
        Some(raw_value)
      }
      let raw_version = form.get("version").unwrap_or("0").trim().to_owned()
      let version = @string.parse_int64(raw_version) catch {
        _ => raise @domain.BadRequest(message="Invalid secret version.")
      }
      let visibility = form.get("visibility").unwrap_or("all")
      let raw_repos = form.get("repositories").unwrap_or("")
      let repositories : Array[String] = []
      for part in raw_repos.split(",") {
        let item = part.trim().to_owned()
        if !item.is_empty() {
          repositories.push(item)
        }
      }
      let branch = form.get("branch").unwrap_or("")
      let workflow_path = form.get("workflow_path").unwrap_or("")
      ignore(
        @runtime.save_org_secret(
          pool,
          actor,
          team,
          name,
          value,
          version,
          visibility~,
          repositories~,
          branch~,
          workflow_path~,
        ),
      )
      "/\{team.name_key}?tab=settings&notice=secret-saved"
    })
  })
  ctx.post("/:owner/-/settings/secrets/:secret/delete", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(
      req,
      "org-settings-secrets:\{team.id}",
    )
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_settings_action(req, res, actor, team, () => {
      let name = @web_context.required_param(req, "secret", "secret")
      let version = @web_context.positive_resource_number(
        form.get("version").unwrap_or(""),
      )
      @runtime.delete_team_secret(pool, actor, team, name, version)
      "/\{team.name_key}?tab=settings&notice=secret-deleted"
    })
  })
  ctx.post("/:owner/-/settings/webhooks", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(
      req,
      "org-settings-webhooks:\{team.id}",
    )
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_settings_action(req, res, actor, team, () => {
      let url = form.get("url").unwrap_or("").trim().to_owned()
      let secret = form.get("secret").unwrap_or("")
      let events = @webhooks.event_kinds.filter(kind => {
        form.get("event_" + kind.name()) == Some("1")
      })
      let active = form.get("active") == Some("1")
      ignore(
        @webhooks.create_org_hook(
          pool, actor, team, url, secret, events, active, policy,
        ),
      )
      "/\{team.name_key}?tab=settings&notice=webhook-created"
    })
  })
  ctx.post("/:owner/-/settings/webhooks/:hook/ping", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let _ = @web_context.protected_form(req, "org-settings-webhooks:\{team.id}")
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_settings_action(req, res, actor, team, () => {
      let id = @web_context.positive_resource_number(
        @web_context.required_param(req, "hook", "webhook"),
      )
      @webhooks.ping_org_hook(pool, actor, team, id)
      "/\{team.name_key}?tab=settings&notice=webhook-pinged"
    })
  })
  ctx.post("/:owner/-/settings/webhooks/:hook/delete", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(
      req,
      "org-settings-webhooks:\{team.id}",
    )
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_settings_action(req, res, actor, team, () => {
      let id = @web_context.positive_resource_number(
        @web_context.required_param(req, "hook", "webhook"),
      )
      let version = @web_context.positive_resource_number(
        form.get("version").unwrap_or(""),
      )
      @webhooks.delete_org_hook(pool, actor, team, id, version)
      "/\{team.name_key}?tab=settings&notice=webhook-deleted"
    })
  })
  ctx.post("/:owner/-/settings/delete", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(
      req,
      "org-settings-delete:\{team.id}",
    )
    respond_settings_action(req, res, actor, team, () => {
      let confirmation = form.get("confirmation").unwrap_or("")
      @identity.delete_empty_team(pool, actor, team, confirmation)
      "/-/orgs?notice=deleted"
    })
  })
  register_org_team_routes(ctx)
})
