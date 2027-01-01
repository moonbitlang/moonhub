///|
fn require_invitation_id(
  req : @moonback.Request,
) -> Int64 raise @domain.AppError {
  let raw = @web_context.required_param(req, "invitation", "invitation")
  @string.parse_int64(raw) catch {
    _ => raise @domain.BadRequest(message="invalid invitation")
  }
}

///|
fn require_member_id(
  req : @moonback.Request,
) -> @domain.UserId raise @domain.AppError {
  let raw = @web_context.required_param(req, "member", "member")
  let id = @string.parse_int64(raw) catch {
    _ => raise @domain.BadRequest(message="invalid member")
  }
  @domain.UserId::new(id) catch {
    _ => raise @domain.BadRequest(message="invalid member")
  }
}

///|
pub let teams_module : @moonback.Module = Module(ctx => {
  let asset_path_map = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  async fn respond_member_action(
    req : @moonback.Request,
    res : @moonback.Responder,
    actor : @domain.CurrentUser,
    team : @identity.TeamSummary,
    action : async () -> String,
  ) -> Unit {
    let result = Ok(action()) catch {
      @domain.BadRequest(message~) => Err(message)
      err => raise err
    }
    match result {
      Ok(location) =>
        res.send_void(
          status=303,
          headers=@web_context.private_page_headers(location~),
        )
      Err(message) => {
        let actor_role = @identity.team_role(pool, actor, team.id)
        let can_manage = actor.is_site_admin ||
          actor_role is Some("owner" | "admin")
        res.send_html(
          render_team_detail(
            asset_path_map,
            req,
            actor,
            team,
            @identity.list_team_members(pool, team),
            @identity.list_invitations(pool, team),
            repositories=@repository.namespace_repositories(
              pool,
              Some(actor),
              team,
              can_manage,
            ),
            can_manage~,
            actor_role~,
            member_error=Some(message),
            active_tab="members",
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
      }
    }
  }
  ctx.get("/-/orgs", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let teams = @identity.list_teams(pool, actor)
    let invitations = @identity.pending_team_invitations(pool, actor)
    let notice = match req.query().get("notice") {
      Some("left") => Some("You left the organization.")
      Some("deleted") => Some("Organization deleted.")
      _ => None
    }
    res.send_html(
      render_teams(
        asset_path_map,
        actor,
        teams,
        invitations,
        @web_context.request_form_token(req, "accept-team-invitation"),
        notice~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.get("/-/orgs/new", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    res.send_html(
      render_new_team(
        asset_path_map,
        actor,
        @web_context.request_form_token(req, "team-create"),
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/-/orgs", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let form = @web_context.protected_form(req, "team-create")
    let csrf = @web_context.request_form_token(req, "team-create")
    let name_key = @web_context.required_form_value(
      form, "name_key", "organization name_key",
    )
    let display_name = @web_context.required_form_value(
      form, "display_name", "organization display name",
    )
    if !@domain.valid_name_key(name_key) {
      res.send_html(
        render_new_team(
          asset_path_map,
          actor,
          csrf,
          Some(
            "Invalid namespace name; assets, api and twirp are reserved for system routes.",
          ),
        ),
        status=400,
        headers=@web_context.private_page_headers(),
      )
    } else {
      let created = Ok(
        @identity.create_team(pool, actor, name_key, display_name),
      ) catch {
        @domain.BadRequest(message~) => Err(message)
        err => raise err
      }
      match created {
        Err(message) =>
          res.send_html(
            render_new_team(asset_path_map, actor, csrf, Some(message)),
            status=400,
            headers=@web_context.private_page_headers(),
          )
        Ok(false) =>
          res.send_html(
            render_new_team(
              asset_path_map,
              actor,
              csrf,
              Some("organization already exists"),
            ),
            status=400,
            headers=@web_context.private_page_headers(),
          )
        Ok(true) =>
          res.send_void(
            status=303,
            headers=@web_context.private_page_headers(location="/\{name_key}"),
          )
      }
    }
  })
  ctx.post("/-/orgs/invitations/:invitation/accept", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let _ = @web_context.protected_form(req, "accept-team-invitation")
    let name_key = @identity.accept_team_invitation(
      pool,
      actor,
      require_invitation_id(req),
    )
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="/\{name_key}?tab=members",
      ),
    )
  })
  ctx.get("/-/teams", async fn(req, res) {
    let location = match req.query().get("notice") {
      Some("left" | "deleted" as notice) => "/-/orgs?notice=\{notice}"
      _ => "/-/orgs"
    }
    res.send_void(
      status=308,
      headers=@web_context.private_page_headers(location~),
    )
  })
  ctx.get("/-/teams/new", async fn(_req, res) {
    res.send_void(
      status=308,
      headers=@web_context.private_page_headers(location="/-/orgs/new"),
    )
  })
  ctx.post("/-/teams", async fn(_req, res) {
    res.send_void(
      status=308,
      headers=@web_context.private_page_headers(location="/-/orgs"),
    )
  })
  ctx.post("/-/teams/invitations/:invitation/accept", async fn(req, res) {
    let invitation_id = require_invitation_id(req)
    res.send_void(
      status=308,
      headers=@web_context.private_page_headers(
        location="/-/orgs/invitations/\{invitation_id}/accept",
      ),
    )
  })
  ctx.post("/:owner/-/invitations", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(req, "team-invite:\{team.id}")
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    let recipient = form.get("email").unwrap_or("")
    let role = @web_context.optional_form_value(form, "role").unwrap_or(
      "member",
    )
    let bad_message = try {
      let _ = @identity.invite_team_member(pool, actor, team, recipient, role)
      None
    } catch {
      @domain.BadRequest(message~) => Some(message)
      err => raise err
    }
    if bad_message is Some(message) {
      let actor_role = @identity.team_role(pool, actor, team.id)
      let can_manage = actor.is_site_admin ||
        actor_role is Some("owner" | "admin")
      res.send_html(
        render_team_detail(
          asset_path_map,
          req,
          actor,
          team,
          @identity.list_team_members(pool, team),
          @identity.list_invitations(pool, team),
          repositories=@repository.team_repositories(pool, team),
          can_manage~,
          actor_role~,
          message=Some(message),
          active_tab="invitations",
          invite_open=true,
          invitation_form=form,
        ),
        status=400,
        headers=@web_context.private_page_headers(),
      )
    } else {
      res.send_void(
        status=303,
        headers=@web_context.redirect_headers(
          "/\{team.name_key}?tab=invitations&notice=invited",
        ),
      )
    }
  })
  ctx.post("/:owner/-/invitations/:invitation/credentials", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let team = @web_context.require_organization_namespace(pool, req)
    let _ = @web_context.protected_form(
      req,
      "invitation-credentials:\{team.id}",
    )
    let details = @identity.invitation_credentials(
      pool,
      actor,
      team.id,
      require_invitation_id(req),
    )
    res.send_html(
      render_invitation_credentials(asset_path_map, actor, team, details),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/-/invitations/:invitation/revoke", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let _ = @web_context.protected_form(
      req,
      "team-invitation-revoke:\{team.id}",
    )
    let invitation_id = require_invitation_id(req)
    let _ = @identity.revoke_invitation(pool, actor, team.id, invitation_id)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="/\{team.name_key}?tab=invitations&notice=revoked",
      ),
    )
  })
  ctx.post("/:owner/-/invitations/:invitation/resend", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let _ = @web_context.protected_form(
      req,
      "team-invitation-resend:\{team.id}",
    )
    let invitation_id = require_invitation_id(req)
    let _ = @identity.resend_invitation_email(
      pool,
      actor,
      team.id,
      invitation_id,
    )
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="/\{team.name_key}?tab=invitations&notice=resent",
      ),
    )
  })
  ctx.post("/:owner/-/members/:member/role", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let form = @web_context.protected_form(req, "team-member-role:\{team.id}")
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_member_action(req, res, actor, team, () => {
      let target_user_id = require_member_id(req)
      let role = @web_context.required_form_value(form, "role", "member role")
      @identity.update_team_member_role(pool, actor, team, target_user_id, role)
      "/\{team.name_key}?tab=members&notice=role-updated"
    })
  })
  ctx.post("/:owner/-/members/:member/remove", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let _ = @web_context.protected_form(req, "team-member-remove:\{team.id}")
    guard @identity.can_manage_team(pool, actor, team.id) else {
      raise @domain.Forbidden(message="team admin required")
    }
    respond_member_action(req, res, actor, team, () => {
      let target_user_id = require_member_id(req)
      @identity.remove_team_member(pool, actor, team, target_user_id)
      if target_user_id == actor.id && !actor.is_site_admin {
        "/-/orgs?notice=left"
      } else {
        "/\{team.name_key}?tab=members&notice=member-removed"
      }
    })
  })
  ctx.post("/:owner/-/members/leave", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let team = @web_context.require_organization_namespace(pool, req)
    let _ = @web_context.protected_form(req, "team-leave:\{team.id}")
    respond_member_action(req, res, actor, team, () => {
      @identity.leave_team(pool, actor, team)
      "/-/orgs?notice=left"
    })
  })
})
