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
    version: @v1.Version::new(secret.version),
    created_at: @dto.timestamp(secret.created_at),
    updated_at: @dto.timestamp(secret.updated_at),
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
let orgs_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let policy = ctx.require(@web_context.webhook_policy_key)
  ctx.get(
    "/orgs/:org",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let team = require_org_team(pool, req)
      @identity.require_team_member_access(pool, actor, team)
      let member_count = @identity.count_team_members(pool, team)
      let repos = @repository.namespace_repositories(
        pool,
        Some(actor),
        team,
        false,
      )
      let role = @identity.team_role(pool, actor, team.id)
      @v1.OrgSummary::{
        id: @v1.ResourceId::new(team.id),
        name_key: team.name_key,
        display_name: team.display_name,
        kind: team.kind,
        member_count: @v1.Count::new(member_count),
        repository_count: @v1.Count::new(repos.length().to_int64()),
        role,
      }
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
              user_id: @v1.ResourceId::new(item.user_id.0),
              name_key: item.name_key,
              display_name: item.display_name,
              role: item.role,
            } : @v1.OrgMember)
        }),
      }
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
      let saved = @runtime.save_team_secret(
        pool,
        actor,
        team,
        name,
        body.value,
        version,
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
})
