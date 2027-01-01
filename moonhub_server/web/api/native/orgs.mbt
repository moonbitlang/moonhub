///|
async fn require_org_team(
  pool : @database.Database,
  req : @moonback.Request,
) -> @identity.TeamSummary {
  let org = @web_context.required_param(req, "org", "organization")
  guard @identity.get_team_by_name_key(pool, org) is Some(team) &&
    team.kind == "org" else {
    raise @domain.NotFound(message="organization not found")
  }
  team
}

///|
fn org_secret_response(
  secret : @runtime.TeamSecret,
) -> @v1.OrgSecretMetadata raise {
  {
    name: secret.name,
    visibility: secret.visibility,
    repositories: secret.repositories,
    branch: secret.branch,
    workflow_path: secret.workflow_path,
    version: @v1.Version::new(secret.version),
    created_at: @dto.timestamp(secret.created_at),
    updated_at: @dto.timestamp(secret.updated_at),
  }
}

///|
fn org_team_response(
  team : @identity.OrgTeamSummary,
) -> @v1.OrgTeamSummary raise {
  {
    id: @v1.ResourceId::new(team.id),
    slug: team.slug,
    display_name: team.display_name,
    description: team.description,
    member_count: @v1.Count::new(team.member_count),
    repository_count: @v1.Count::new(team.repository_count),
    created_at: @dto.timestamp(team.created_at),
    updated_at: @dto.timestamp(team.updated_at),
  }
}

///|
fn org_team_member_response(
  person : @identity.OrgTeamMember,
) -> @v1.OrgTeamMember {
  {
    user_id: person.user_id,
    name_key: person.name_key,
    display_name: person.display_name,
    role: person.role,
    created_at: @dto.timestamp(person.created_at),
  }
}

///|
fn org_team_repository_response(
  repo : @identity.OrgTeamRepository,
) -> @v1.OrgTeamRepository raise {
  {
    repository_id: @v1.ResourceId::new(repo.repository_id.0),
    name: repo.name,
    visibility: repo.visibility,
    role: repo.role,
    created_at: @dto.timestamp(repo.created_at),
  }
}

///|
fn org_webhook_response(hook : @webhooks.Hook) -> @v1.OrgWebhook raise {
  {
    id: @v1.ResourceId::new(hook.id),
    url: hook.url,
    events: hook.events.map(e => e.name()),
    active: hook.active,
    version: @v1.Version::new(hook.version),
  }
}

///|
fn org_webhook_delivery_response(
  delivery : @webhooks.Delivery,
) -> @v1.OrgWebhookDelivery raise {
  {
    id: @v1.ResourceId::new(delivery.id),
    event_id: @v1.ResourceId::new(delivery.event_id),
    kind: delivery.kind,
    status: delivery.status,
    attempts: @v1.Count::new(delivery.attempts),
    response_code: @v1.Count::new(delivery.response_code),
    error: delivery.error,
    created_at: @dto.timestamp(delivery.created_at),
  }
}

///|
async fn org_summary_response(
  pool : @database.Database,
  actor : @domain.CurrentUser,
  team : @identity.TeamSummary,
) -> @v1.OrgSummary {
  let member_count = @identity.count_team_members(pool, team)
  let repos = @repository.namespace_repositories(pool, Some(actor), team, false)
  let role = @identity.team_role(pool, actor, team.id)
  {
    id: @v1.ResourceId::new(team.organization_id.unwrap_or(team.id)),
    name_key: team.name_key,
    display_name: team.display_name,
    kind: team.kind,
    default_repo_permission: team.default_repo_permission,
    member_count: @v1.Count::new(member_count),
    repository_count: @v1.Count::new(repos.length().to_int64()),
    role,
  }
}

///|
fn org_invitation_response(
  invitation : @identity.InvitationSummary,
) -> @v1.OrgInvitation raise {
  {
    id: @v1.ResourceId::new(invitation.id),
    name_key: invitation.name_key,
    display_name: invitation.display_name,
    email: invitation.email,
    role: invitation.role,
    status: invitation.status,
  }
}

///|
let orgs_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let policy = ctx.require(@web_context.webhook_policy_key)
  ctx.get(
    "/orgs",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let teams = @identity.list_teams(pool, actor)
      let items : Array[@v1.OrgSummary] = []
      for team in teams {
        items.push(org_summary_response(pool, actor, team))
      }
      @v1.ListResponse::{ items, }
    }),
  )
  ctx.post(
    "/orgs",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let body : @v1.CreateOrg = read_request(req)
      let name_key = body.name_key.trim().to_owned()
      let display_name = body.display_name.trim().to_owned()
      guard @domain.valid_name_key(name_key) else {
        raise @domain.BadRequest(
          message="Invalid namespace name; assets, api and twirp are reserved for system routes.",
        )
      }
      guard @identity.create_team(pool, actor, name_key, display_name) else {
        raise @commands.MergeConflict(
          code="conflict",
          message="organization already exists",
        )
      }
      guard @identity.get_team_by_name_key(pool, name_key) is Some(team) else {
        raise @domain.NotFound(message="organization not found")
      }
      org_summary_response(pool, actor, team)
    }),
  )
  ctx.get(
    "/orgs/:org",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      @identity.require_team_member_access(pool, actor, team)
      org_summary_response(pool, actor, team)
    }),
  )
  ctx.add_route(
    Patch,
    "/orgs/:org",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let body : @v1.UpdateOrg = read_request(req)
      let next_display_name = body.display_name.unwrap_or(team.display_name)
      let next_perm = body.default_repo_permission.unwrap_or(
        team.default_repo_permission,
      )
      let updated = @identity.update_org_settings(
        pool, actor, team, next_display_name, next_perm,
      )
      org_summary_response(pool, actor, updated)
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let confirm = req.query().get("confirm").unwrap_or("")
      @identity.delete_empty_team(pool, actor, team, confirm)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/orgs/:org/members",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      @identity.require_team_member_access(pool, actor, team)
      let members = @identity.list_team_members(pool, team)
      @v1.ListResponse::{
        items: members.map(item => {
          (
            {
              user_id: item.user_id,
              name_key: item.name_key,
              display_name: item.display_name,
              role: item.role,
            } : @v1.OrgMember)
        }),
      }
    }),
  )
  ctx.add_route(
    Patch,
    "/orgs/:org/members/:user",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let username = @web_context.required_param(req, "user", "member")
      let body : @v1.UpdateOrgMemberRole = read_request(req)
      let target = @identity.active_user_by_name(pool, username)
      @identity.update_team_member_role(
        pool,
        actor,
        team,
        target.id,
        body.role.trim().to_lower().to_owned(),
      )
      let role = @identity.team_role(pool, target, team.id).unwrap_or(
        body.role.trim().to_lower().to_owned(),
      )
      @v1.OrgMember::{
        user_id: target.id,
        name_key: target.name_key,
        display_name: target.display_name,
        role,
      }
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org/members/:user",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let username = @web_context.required_param(req, "user", "member")
      let target = @identity.active_user_by_name(pool, username)
      @identity.remove_team_member(pool, actor, team, target.id)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/orgs/:org/invitations",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      guard @identity.can_manage_team(pool, actor, team.id) else {
        raise @domain.Forbidden(message="organization owner or admin required")
      }
      let items = @identity.list_invitations(pool, team)
      @v1.ListResponse::{ items: items.map(org_invitation_response), }
    }),
  )
  ctx.post(
    "/orgs/:org/invitations",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let body : @v1.CreateOrgInvitation = read_request(req)
      let role = body.role.unwrap_or("member").trim().to_lower().to_owned()
      let id = @identity.invite_team_member(
        pool,
        actor,
        team,
        body.recipient,
        role,
      )
      let items = @identity.list_invitations(pool, team)
      match items.iter().find_first(item => item.id == id) {
        Some(inv) => org_invitation_response(inv)
        None =>
          @v1.OrgInvitation::{
            id: @v1.ResourceId::new(id),
            name_key: body.recipient.trim().to_owned(),
            display_name: "Existing account",
            email: None,
            role: Some(role),
            status: "sent",
          }
      }
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org/invitations/:id",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let id = @common.number(
        @web_context.required_param(req, "id", "invitation"),
      )
      ignore(@identity.revoke_invitation(pool, actor, team.id, id))
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/orgs/:org/repos",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      @identity.require_team_member_access(pool, actor, team)
      let (items, has_more) = @repository.list_accessible_repositories(
        pool,
        actor,
        Some(team.name_key),
        @common.page(req),
      )
      @v1.PageResponse::{ items: items.map(repo => repo.path()), has_more, }
    }),
  )
  ctx.get(
    "/orgs/:org/secrets",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      let secrets = @runtime.list_team_secrets(pool, actor, team)
      @v1.ListResponse::{ items: secrets.map(org_secret_response), }
    }),
  )
  ctx.add_route(
    Put,
    "/orgs/:org/secrets/:name",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let name = @web_context.required_param(req, "name", "secret")
      let body : @v1.SaveOrgSecret = read_request(req, body_limit=327680)
      let version = body.version.map(v => v.0).unwrap_or(0L)
      let saved = @runtime.save_org_secret(
        pool,
        actor,
        team,
        name,
        body.value,
        version,
        visibility=body.visibility.unwrap_or("all"),
        repositories=body.repositories.unwrap_or([]),
        branch=body.branch.unwrap_or(""),
        workflow_path=body.workflow_path.unwrap_or(""),
      )
      org_secret_response(saved)
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org/secrets/:name",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let name = @web_context.required_param(req, "name", "secret")
      let version = @common.number(
        req
        .query()
        .get("version")
        .unwrap_or_else(() => {
          raise @domain.BadRequest(message="version query parameter required")
        }),
      )
      @runtime.delete_team_secret(pool, actor, team, name, version)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/orgs/:org/webhooks",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      let hooks = @webhooks.list_org_hooks(pool, actor, team)
      @v1.ListResponse::{ items: hooks.map(org_webhook_response), }
    }),
  )
  ctx.post(
    "/orgs/:org/webhooks",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let body : @v1.CreateOrgWebhook = read_request(req)
      let hook = @webhooks.create_org_hook(
        pool,
        actor,
        team,
        body.url,
        body.secret,
        @webhooks.parse_events(body.events),
        body.active.unwrap_or(true),
        policy,
      )
      org_webhook_response(hook)
    }),
  )
  ctx.add_route(
    Patch,
    "/orgs/:org/webhooks/:id",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let id = @common.number(@web_context.required_param(req, "id", "webhook"))
      let body : @v1.UpdateOrgWebhook = read_request(req)
      let hook = @webhooks.update_org_hook(
        pool,
        actor,
        team,
        id,
        body.version.0,
        body.url,
        body.secret.unwrap_or(""),
        @webhooks.parse_events(body.events),
        body.active.unwrap_or(true),
        policy,
      )
      org_webhook_response(hook)
    }),
  )
  ctx.post(
    "/orgs/:org/webhooks/:id/ping",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let id = @common.number(@web_context.required_param(req, "id", "webhook"))
      @webhooks.ping_org_hook(pool, actor, team, id)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.post(
    "/orgs/:org/webhooks/:id/deliveries/:delivery/redeliver",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let id = @common.number(@web_context.required_param(req, "id", "webhook"))
      let delivery = @common.number(
        @web_context.required_param(req, "delivery", "delivery"),
      )
      @webhooks.redeliver_org_delivery(pool, actor, team, id, delivery)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org/webhooks/:id",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let team = require_org_team(pool, req)
      let id = @common.number(@web_context.required_param(req, "id", "webhook"))
      let version = @common.number(
        req
        .query()
        .get("version")
        .unwrap_or_else(() => {
          raise @domain.BadRequest(message="version query parameter required")
        }),
      )
      @webhooks.delete_org_hook(pool, actor, team, id, version)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/orgs/:org/webhooks/:id/deliveries",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      let id = @common.number(@web_context.required_param(req, "id", "webhook"))
      let rows = @webhooks.list_org_deliveries(pool, actor, team, id)
      @v1.ListResponse::{ items: rows.map(org_webhook_delivery_response), }
    }),
  )
  ctx.get(
    "/orgs/:org/teams",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let org = require_org_team(pool, req)
      let items = @identity.list_org_teams(pool, actor, org)
      @v1.ListResponse::{ items: items.map(org_team_response), }
    }),
  )
  ctx.post(
    "/orgs/:org/teams",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let org = require_org_team(pool, req)
      let body : @v1.CreateOrgTeam = read_request(req)
      let created = @identity.create_org_team(
        pool,
        actor,
        org,
        body.slug,
        body.display_name,
        description=body.description.unwrap_or(""),
      ) catch {
        @domain.StaleVersion(message~) =>
          raise @commands.MergeConflict(code="conflict", message~)
        err => raise err
      }
      org_team_response(created)
    }),
  )
  ctx.get(
    "/orgs/:org/teams/:slug",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let team = @identity.get_org_team(pool, actor, org, slug)
      org_team_response(team)
    }),
  )
  ctx.add_route(
    Patch,
    "/orgs/:org/teams/:slug",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let body : @v1.UpdateOrgTeam = read_request(req)
      let updated = @identity.update_org_team(
        pool,
        actor,
        org,
        slug,
        new_slug=body.slug,
        display_name=body.display_name,
        description=body.description,
      ) catch {
        @domain.StaleVersion(message~) =>
          raise @commands.MergeConflict(code="conflict", message~)
        err => raise err
      }
      org_team_response(updated)
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org/teams/:slug",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      @identity.delete_org_team(pool, actor, org, slug)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/orgs/:org/teams/:slug/members",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let members = @identity.list_org_team_members(pool, actor, org, slug)
      @v1.ListResponse::{ items: members.map(org_team_member_response), }
    }),
  )
  ctx.add_route(
    Put,
    "/orgs/:org/teams/:slug/members/:user",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let username = @web_context.required_param(req, "user", "member")
      let body : @v1.SetOrgTeamMember = read_request(req)
      let saved = @identity.set_org_team_member(
        pool,
        actor,
        org,
        slug,
        username,
        body.role.unwrap_or("member"),
      )
      org_team_member_response(saved)
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org/teams/:slug/members/:user",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let username = @web_context.required_param(req, "user", "member")
      @identity.remove_org_team_member(pool, actor, org, slug, username)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  ctx.get(
    "/orgs/:org/teams/:slug/repos",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let repos = @identity.list_org_team_repositories(pool, actor, org, slug)
      @v1.ListResponse::{ items: repos.map(org_team_repository_response), }
    }),
  )
  ctx.add_route(
    Put,
    "/orgs/:org/teams/:slug/repos/:repo",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let repo_name = @web_context.required_param(req, "repo", "repository")
      let body : @v1.SetOrgTeamRepository = read_request(req)
      let saved = @identity.set_org_team_repository(
        pool,
        actor,
        org,
        slug,
        repo_name,
        body.role,
      )
      org_team_repository_response(saved)
    }),
  )
  ctx.add_route(
    Delete,
    "/orgs/:org/teams/:slug/repos/:repo",
    api_handler(req => {
      let actor = api_actor(pool, req, "write")
      let org = require_org_team(pool, req)
      let slug = @web_context.required_param(req, "slug", "team")
      let repo_name = @web_context.required_param(req, "repo", "repository")
      @identity.remove_org_team_repository(pool, actor, org, slug, repo_name)
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
})
