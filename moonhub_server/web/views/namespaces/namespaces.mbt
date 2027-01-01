///|
fn valid_namespace_tab(tab : String) -> Bool {
  ["repositories", "teams", "members", "invitations", "settings"].contains(tab)
}

///|
pub let namespaces_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  ctx.get("/:owner", async fn(req, res) {
    let viewer = @web_context.current_user_from_request(req)
    let team = @web_context.require_owner_namespace(pool, req)
    if team.kind == "personal" {
      let can_manage = if viewer is Some(actor) {
        @identity.can_manage_team(pool, actor, team.id)
      } else {
        false
      }
      res.send_html(
        render_namespace(
          assets,
          viewer,
          team,
          @repository.namespace_repositories(pool, viewer, team, can_manage),
          can_manage,
        ),
        headers=@web_context.private_page_headers(),
      )
      return
    }
    let active_tab = req.query().get("tab").unwrap_or("repositories")
    guard valid_namespace_tab(active_tab) else {
      raise @domain.BadRequest(message="invalid team view")
    }
    let (member_actor, actor_role) = match viewer {
      Some(actor) => {
        let role = @identity.team_role(pool, actor, team.id)
        if actor.is_site_admin || role is Some(_) {
          (Some(actor), role)
        } else {
          (None, None)
        }
      }
      None => (None, None)
    }
    guard member_actor is Some(actor) else {
      // Member and invitation views stay private to the team.
      if active_tab != "repositories" {
        raise @domain.Forbidden(message="team access required")
      }
      res.send_html(
        render_namespace(
          assets,
          viewer,
          team,
          @repository.namespace_repositories(pool, viewer, team, false),
          false,
        ),
        headers=@web_context.private_page_headers(),
      )
      return
    }
    let can_manage = actor.is_site_admin ||
      actor_role is Some("owner" | "admin")
    if active_tab == "settings" && !can_manage {
      raise @domain.Forbidden(message="team admin required")
    }
    let (members, member_count) = if active_tab == "members" {
      let rows = @identity.list_team_members(pool, team)
      (rows, rows.length().to_int64())
    } else {
      ([], @identity.count_team_members(pool, team))
    }
    let invitations = @identity.list_invitations(pool, team)
    let org_teams = if active_tab == "teams" {
      @identity.list_org_teams(pool, actor, team)
    } else {
      []
    }
    let (org_secrets, org_webhooks) = if active_tab == "settings" {
      (
        @runtime.list_team_secrets(pool, actor, team),
        @webhooks.list_org_hooks(pool, actor, team),
      )
    } else {
      ([], [])
    }
    res.send_html(
      render_team_detail(
        assets,
        req,
        actor,
        team,
        members,
        invitations,
        member_count=Some(member_count),
        repositories=@repository.namespace_repositories(
          pool,
          Some(actor),
          team,
          can_manage,
        ),
        can_manage~,
        actor_role~,
        active_tab~,
        invite_open=req.query().get("invite") == Some("1"),
        org_teams~,
        org_secrets~,
        org_webhooks~,
        notice=match req.query().get("notice") {
          Some("invited") => Some("Invitation created.")
          Some("revoked") => Some("Invitation revoked.")
          Some("resent") => Some("Invitation email queued.")
          Some("role-updated") => Some("Member role updated.")
          Some("member-removed") => Some("Member removed.")
          Some("team-created") => Some("Team created.")
          Some("team-deleted") => Some("Team deleted.")
          Some("profile-updated") => Some("Organization display name updated.")
          Some("permission-updated") =>
            Some(
              "Default repository permission updated to \{org_default_repo_permission_label(team.default_repo_permission)}.",
            )
          Some("settings-updated") =>
            Some(
              "Organization display name and default repository permission (\{org_default_repo_permission_label(team.default_repo_permission)}) updated.",
            )
          Some("settings-saved") => Some("Organization settings saved.")
          Some("secret-saved") => Some("Organization secret saved.")
          Some("secret-deleted") => Some("Organization secret deleted.")
          Some("webhook-created") => Some("Organization webhook created.")
          Some("webhook-pinged") => Some("Organization webhook ping queued.")
          Some("webhook-deleted") => Some("Organization webhook deleted.")
          _ => None
        },
      ),
      headers=@web_context.private_page_headers(),
    )
  })
})
