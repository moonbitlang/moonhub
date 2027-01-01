///|
fn render_org_team_detail(
  assets : Map[String, String],
  req : @moonback.Request,
  actor : @domain.CurrentUser,
  org : @identity.TeamSummary,
  team : @identity.OrgTeamSummary,
  members : Array[@identity.OrgTeamMember],
  repos : Array[@identity.OrgTeamRepository],
  actor_role : String?,
  can_manage_org : Bool,
  can_manage_members : Bool,
  notice~ : String? = None,
  error~ : String? = None,
) -> @moonback.Html raise @domain.AppError {
  let base = "/\{org.name_key}/-/teams/\{team.slug}"
  let edit_csrf = @web_context.request_form_token(
    req,
    "org-team-edit:\{org.id}:\{team.id}",
  )
  let delete_csrf = @web_context.request_form_token(
    req,
    "org-team-delete:\{org.id}:\{team.id}",
  )
  let member_csrf = @web_context.request_form_token(
    req,
    "org-team-member:\{org.id}:\{team.id}",
  )
  let repo_csrf = @web_context.request_form_token(
    req,
    "org-team-repo:\{org.id}:\{team.id}",
  )
  @web_ui.layout(
    "\{team.display_name} · \{org.display_name}",
    assets,
    Html(b => {
      b <+
        "<section class=\"page-heading team-heading\"><div><h1>\{team.display_name}</h1><p class=\"page-subtitle\">@\{org.name_key}/\{team.slug}<span class=\"metadata-separator\" aria-hidden=\"true\">/</span>\{members.length().to_string()} members<span class=\"metadata-separator\" aria-hidden=\"true\">/</span>\{repos.length().to_string()} repositories</p>"
      if !team.description.is_empty() {
        b <+ "<p class=\"muted\">\{team.description}</p>"
      }
      b <+
        "</div><a class=\"secondary-button button-link\" href=\"/\{org.name_key}?tab=teams\">All teams</a></section>"
      if notice is Some(msg) {
        b <+
          "<p class=\"settings-success\" role=\"status\"><span class=\"ui-icon\" data-icon=\"circle-check\" aria-hidden=\"true\"></span>\{msg}</p>"
      }
      if error is Some(msg) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{msg}</p>"
      }
      b <+ "<section class=\"ssh-settings\">"
      // Members section
      b <+ "<section class=\"panel\"><h2>Team members</h2>"
      if can_manage_members {
        b <+
          "<form class=\"form-stack\" method=\"post\" action=\"\{base}/members\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{member_csrf}\"><div class=\"invite-fields\"><label class=\"field\" for=\"team-member-username\"><span>Organization member username</span><input id=\"team-member-username\" name=\"username\" autocomplete=\"off\" autocapitalize=\"none\" spellcheck=\"false\" required></label><div class=\"field\"><label for=\"team-member-role\">Role</label><select id=\"team-member-role\" name=\"role\"><option value=\"member\" selected>Member</option><option value=\"maintainer\">Maintainer</option></select></div></div><div class=\"form-actions\"><button type=\"submit\">Save member</button></div></form>"
      }
      b <+
        "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"members-table\"><thead><tr><th>Member</th><th>Role</th>"
      if can_manage_members {
        b <+ "<th><span class=\"sr-only\">Actions</span></th>"
      }
      b <+ "</tr></thead><tbody>"
      if members.is_empty() {
        let colspan = if can_manage_members { "3" } else { "2" }
        b <+
          "<tr><td colspan=\"\{colspan}\" class=\"muted\">No team members.</td></tr>"
      } else {
        for person in members {
          b <+
            "<tr><td><strong>\{person.display_name}</strong><div class=\"cell-secondary\">\{person.name_key}</div></td><td><span class=\"role-label\">\{person.role}</span></td>"
          if can_manage_members {
            b <+
              "<td><form class=\"inline-form\" method=\"post\" action=\"\{base}/members/\{person.name_key}/remove\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{member_csrf}\"><button class=\"danger-button secondary-button\" type=\"submit\">Remove</button></form></td>"
          }
          b <+ "</tr>"
        }
      }
      b <+ "</tbody></table></div></div></section>"
      // Repositories section
      b <+ "<section class=\"panel\"><h2>Repositories</h2>"
      if can_manage_org {
        b <+
          "<form class=\"form-stack\" method=\"post\" action=\"\{base}/repos\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{repo_csrf}\"><div class=\"invite-fields\"><label class=\"field\" for=\"team-repo-name\"><span>Organization repository</span><input id=\"team-repo-name\" name=\"repository\" autocomplete=\"off\" autocapitalize=\"none\" spellcheck=\"false\" required></label><div class=\"field\"><label for=\"team-repo-role\">Permission</label><select id=\"team-repo-role\" name=\"role\"><option value=\"read\" selected>Read</option><option value=\"write\">Write</option><option value=\"maintain\">Maintain</option></select></div></div><div class=\"form-actions\"><button type=\"submit\">Save repository access</button></div></form>"
      }
      b <+
        "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"members-table\"><thead><tr><th>Repository</th><th>Permission</th>"
      if can_manage_org {
        b <+ "<th><span class=\"sr-only\">Actions</span></th>"
      }
      b <+ "</tr></thead><tbody>"
      if repos.is_empty() {
        let colspan = if can_manage_org { "3" } else { "2" }
        b <+
          "<tr><td colspan=\"\{colspan}\" class=\"muted\">No repositories assigned.</td></tr>"
      } else {
        for item in repos {
          b <+
            "<tr><td><a href=\"/\{org.name_key}/\{item.name}\"><strong>\{item.name}</strong></a><div class=\"cell-secondary\">\{item.visibility}</div></td><td><span class=\"role-label\">\{item.role}</span></td>"
          if can_manage_org {
            b <+
              "<td><form class=\"inline-form\" method=\"post\" action=\"\{base}/repos/\{item.name}/remove\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{repo_csrf}\"><button class=\"danger-button secondary-button\" type=\"submit\">Revoke</button></form></td>"
          }
          b <+ "</tr>"
        }
      }
      b <+ "</tbody></table></div></div></section>"
      if can_manage_org {
        b <+
          "<section class=\"panel\"><h2>Team settings</h2><form class=\"form-stack\" method=\"post\" action=\"\{base}/edit\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{edit_csrf}\"><div class=\"invite-fields\"><label class=\"field\" for=\"team-edit-slug\"><span>Slug</span><input id=\"team-edit-slug\" name=\"slug\" value=\"\{team.slug}\" maxlength=\"40\" required></label><label class=\"field\" for=\"team-edit-name\"><span>Display name</span><input id=\"team-edit-name\" name=\"display_name\" value=\"\{team.display_name}\" maxlength=\"100\" required></label></div><label class=\"field\" for=\"team-edit-description\"><span>Description</span><input id=\"team-edit-description\" name=\"description\" value=\"\{team.description}\" maxlength=\"500\"></label><div class=\"form-actions\"><button type=\"submit\">Save team</button></div></form></section>"
        b <+
          "<section class=\"danger-zone\"><div class=\"danger-zone-panel\"><div class=\"danger-zone-row\"><div><h2>Delete team</h2><p>Delete <strong>\{team.display_name}</strong> (<code>@\{org.name_key}/\{team.slug}</code>) and revoke all team repository permissions.</p></div><form method=\"post\" action=\"\{base}/delete\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{delete_csrf}\"><button class=\"danger-button\" type=\"submit\">Delete team</button></form></div></div></section>"
      }
      b <+ "</section>"
    }),
    current_user=Some(actor),
    navigation=@web_ui.TeamNavigation({ ..org, role: actor_role, }, "teams"),
  )
}

///|
fn register_org_team_routes(ctx : @moonback.ModuleContext) -> Unit raise {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  async fn respond_team_detail_action(
    req : @moonback.Request,
    res : @moonback.Responder,
    actor : @domain.CurrentUser,
    org : @identity.TeamSummary,
    team : @identity.OrgTeamSummary,
    action : async () -> String,
  ) -> Unit {
    let result = Ok(action()) catch {
      @domain.BadRequest(message~) => Err((400, message))
      @domain.NotFound(message~) => Err((404, message))
      @domain.StaleVersion(message~) => Err((409, message))
      err => raise err
    }
    match result {
      Ok(location) =>
        res.send_void(
          status=303,
          headers=@web_context.private_page_headers(location~),
        )
      Err((status, message)) => {
        let actor_role = @identity.team_role(pool, actor, org.id)
        let can_manage_org = actor.is_site_admin ||
          actor_role is Some("owner" | "admin")
        let can_manage_members = @identity.can_manage_org_team_members(
          pool,
          actor,
          org,
          team.id,
        )
        let members = @identity.list_org_team_members(
          pool,
          actor,
          org,
          team.slug,
        )
        let repos = @identity.list_org_team_repositories(
          pool,
          actor,
          org,
          team.slug,
        )
        res.send_html(
          render_org_team_detail(
            assets,
            req,
            actor,
            org,
            team,
            members,
            repos,
            actor_role,
            can_manage_org,
            can_manage_members,
            error=Some(message),
          ),
          status~,
          headers=@web_context.private_page_headers(),
        )
      }
    }
  }
  ctx.post("/:owner/-/teams", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(req, "org-team-create:\{org.id}")
    guard @identity.can_manage_team(pool, actor, org.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    let slug = form.get("slug").unwrap_or("")
    let display_name = form.get("display_name").unwrap_or("")
    let description = form.get("description").unwrap_or("")
    let result = Ok(
      @identity.create_org_team(
        pool,
        actor,
        org,
        slug,
        display_name,
        description~,
      ),
    ) catch {
      @domain.BadRequest(message~) => Err((400, message))
      @domain.StaleVersion(message~) => Err((409, message))
      err => raise err
    }
    match result {
      Ok(created) =>
        res.send_void(
          status=303,
          headers=@web_context.private_page_headers(
            location="/\{org.name_key}/-/teams/\{created.slug}?notice=created",
          ),
        )
      Err((status, message)) => {
        let actor_role = @identity.team_role(pool, actor, org.id)
        let can_manage = actor.is_site_admin ||
          actor_role is Some("owner" | "admin")
        res.send_html(
          render_team_detail(
            assets,
            req,
            actor,
            org,
            [],
            @identity.list_invitations(pool, org),
            member_count=Some(@identity.count_team_members(pool, org)),
            repositories=@repository.namespace_repositories(
              pool,
              Some(actor),
              org,
              can_manage,
            ),
            can_manage~,
            actor_role~,
            active_tab="teams",
            org_teams=@identity.list_org_teams(pool, actor, org),
            team_error=Some(message),
          ),
          status~,
          headers=@web_context.private_page_headers(),
        )
      }
    }
  })
  ctx.get("/:owner/-/teams/:slug", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let slug = @web_context.required_param(req, "slug", "team")
    let team = @identity.get_org_team(pool, actor, org, slug)
    let actor_role = @identity.team_role(pool, actor, org.id)
    let can_manage_org = actor.is_site_admin ||
      actor_role is Some("owner" | "admin")
    let can_manage_members = @identity.can_manage_org_team_members(
      pool,
      actor,
      org,
      team.id,
    )
    let members = @identity.list_org_team_members(pool, actor, org, team.slug)
    let repos = @identity.list_org_team_repositories(
      pool,
      actor,
      org,
      team.slug,
    )
    let notice = match req.query().get("notice") {
      Some("created") => Some("Team created.")
      Some("updated") => Some("Team updated.")
      Some("member-saved") => Some("Team member saved.")
      Some("member-removed") => Some("Team member removed.")
      Some("repo-saved") => Some("Repository permission saved.")
      Some("repo-removed") => Some("Repository permission revoked.")
      _ => None
    }
    res.send_html(
      render_org_team_detail(
        assets,
        req,
        actor,
        org,
        team,
        members,
        repos,
        actor_role,
        can_manage_org,
        can_manage_members,
        notice~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/-/teams/:slug/edit", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let slug = @web_context.required_param(req, "slug", "team")
    let team = @identity.get_org_team(pool, actor, org, slug)
    let form = @web_context.protected_form(
      req,
      "org-team-edit:\{org.id}:\{team.id}",
    )
    respond_team_detail_action(req, res, actor, org, team, () => {
      let updated = @identity.update_org_team(
        pool,
        actor,
        org,
        team.slug,
        new_slug=form.get("slug"),
        display_name=form.get("display_name"),
        description=form.get("description"),
      )
      "/\{org.name_key}/-/teams/\{updated.slug}?notice=updated"
    })
  })
  ctx.post("/:owner/-/teams/:slug/delete", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let slug = @web_context.required_param(req, "slug", "team")
    let team = @identity.get_org_team(pool, actor, org, slug)
    let _ = @web_context.protected_form(
      req,
      "org-team-delete:\{org.id}:\{team.id}",
    )
    respond_team_detail_action(req, res, actor, org, team, () => {
      @identity.delete_org_team(pool, actor, org, team.slug)
      "/\{org.name_key}?tab=teams&notice=team-deleted"
    })
  })
  ctx.post("/:owner/-/teams/:slug/members", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let slug = @web_context.required_param(req, "slug", "team")
    let team = @identity.get_org_team(pool, actor, org, slug)
    let form = @web_context.protected_form(
      req,
      "org-team-member:\{org.id}:\{team.id}",
    )
    respond_team_detail_action(req, res, actor, org, team, () => {
      let username = form.get("username").unwrap_or("")
      let role = form.get("role").unwrap_or("member")
      ignore(
        @identity.set_org_team_member(
          pool,
          actor,
          org,
          team.slug,
          username,
          role,
        ),
      )
      "/\{org.name_key}/-/teams/\{team.slug}?notice=member-saved"
    })
  })
  ctx.post("/:owner/-/teams/:slug/members/:user/remove", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let slug = @web_context.required_param(req, "slug", "team")
    let team = @identity.get_org_team(pool, actor, org, slug)
    let _ = @web_context.protected_form(
      req,
      "org-team-member:\{org.id}:\{team.id}",
    )
    let username = @web_context.required_param(req, "user", "member")
    respond_team_detail_action(req, res, actor, org, team, () => {
      @identity.remove_org_team_member(pool, actor, org, team.slug, username)
      "/\{org.name_key}/-/teams/\{team.slug}?notice=member-removed"
    })
  })
  ctx.post("/:owner/-/teams/:slug/repos", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let slug = @web_context.required_param(req, "slug", "team")
    let team = @identity.get_org_team(pool, actor, org, slug)
    let form = @web_context.protected_form(
      req,
      "org-team-repo:\{org.id}:\{team.id}",
    )
    respond_team_detail_action(req, res, actor, org, team, () => {
      let repo_name = form.get("repository").unwrap_or("")
      let role = form.get("role").unwrap_or("read")
      ignore(
        @identity.set_org_team_repository(
          pool,
          actor,
          org,
          team.slug,
          repo_name,
          role,
        ),
      )
      "/\{org.name_key}/-/teams/\{team.slug}?notice=repo-saved"
    })
  })
  ctx.post("/:owner/-/teams/:slug/repos/:repo/remove", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let org = @web_context.require_organization_namespace(pool, req)
    let slug = @web_context.required_param(req, "slug", "team")
    let team = @identity.get_org_team(pool, actor, org, slug)
    let _ = @web_context.protected_form(
      req,
      "org-team-repo:\{org.id}:\{team.id}",
    )
    let repo_name = @web_context.required_param(req, "repo", "repository")
    respond_team_detail_action(req, res, actor, org, team, () => {
      @identity.remove_org_team_repository(
        pool,
        actor,
        org,
        team.slug,
        repo_name,
      )
      "/\{org.name_key}/-/teams/\{team.slug}?notice=repo-removed"
    })
  })
}
