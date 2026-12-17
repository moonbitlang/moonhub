///|
fn hook_response(hook : @webhooks.Hook) -> @v1.Hook raise {
  {
    id: @v1.ResourceId::new(hook.id),
    url: hook.url,
    events: hook.events.split(",").map(v => v.to_owned()).collect(),
    active: hook.active,
    version: @v1.Version::new(hook.version),
  }
}

///|
let webhooks_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let policy = ctx.require(@web_context.webhook_policy_key)
  ctx.get(
    "/repos/:owner/:repo/hooks",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      @v1.ListResponse::{
        items: @webhooks.list_hooks(pool, actor, @web_context.repo_param(req)).map(
          hook_response,
        ),
      }
    }),
  )
  for updating in [false, true] {
    ctx.post(
      if updating {
        "/repos/:owner/:repo/hooks/:hook"
      } else {
        "/repos/:owner/:repo/hooks"
      },
      api_handler(req => {
        let actor = api_actor(pool, req, "write")
        let repo = @web_context.repo_param(req)
        ignore(@webhooks.require_manager(pool, actor, repo))
        let fields = api_body(req, [
          "url", "secret", "events", "active", "version",
        ])
        let id = if updating {
          @common.number(@web_context.required_param(req, "hook", "webhook"))
        } else {
          0L
        }
        let expected = if updating {
          @common.number(@common.field(fields, "version"))
        } else {
          0L
        }
        guard fields.get("events") is Some(Array(events)) else {
          raise @domain.BadRequest(message="events array required")
        }
        let events = events.map(event => {
          match event {
            String(value) => value
            _ => raise @domain.BadRequest(message="event names must be strings")
          }
        })
        let active = match fields.get("active") {
          None => true
          Some(True) => true
          Some(False) => false
          _ => raise @domain.BadRequest(message="active must be boolean")
        }
        let id = @webhooks.save_hook(
          pool,
          actor,
          repo,
          id,
          expected,
          @common.field(fields, "url"),
          @common.field(fields, "secret", fallback=""),
          events,
          active,
          policy,
        )
        hook_response(@webhooks.get_hook(pool, actor, repo, id))
      }),
    )
  }
  ctx.get(
    "/repos/:owner/:repo/hooks/:hook/deliveries",
    api_handler(req => {
      let actor = api_actor(pool, req, "read")
      let rows = @webhooks.deliveries(
        pool,
        actor,
        @web_context.repo_param(req),
        @common.number(@web_context.required_param(req, "hook", "webhook")),
        page=@common.page(req),
        lookahead=true,
      )
      @v1.PageResponse::{
        items: rows[:Int32::min(50, rows.length())].map(d => {
          (
            {
              id: @v1.ResourceId::new(d.id),
              event_id: @v1.ResourceId::new(d.event_id),
              event: d.kind,
              status: d.status,
              attempts: @v1.Count::new(d.attempts),
              response_code: Nullable(
                if d.response_code == 0L {
                  None
                } else {
                  Some(@v1.Count::new(d.response_code))
                },
              ),
              error: d.error,
              created_at: @dto.timestamp(d.created_at),
              next_attempt_at: @dto.timestamp(d.next_attempt_at),
            } : @v1.Delivery)
        }),
        has_more: rows.length() > 50,
      }
    }),
  )
  ctx.get(
    "/repos/:owner/:repo/hooks/:hook/deliveries/:delivery",
    api_handler(req => {
      @webhooks.delivery_detail(
        pool,
        api_actor(pool, req, "read"),
        @web_context.repo_param(req),
        @common.number(@web_context.required_param(req, "hook", "webhook")),
        @common.number(@web_context.required_param(req, "delivery", "delivery")),
      )
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/hooks/:hook/deliveries/:delivery/redeliver",
    api_handler(req => {
      @webhooks.redeliver(
        pool,
        api_actor(pool, req, "write"),
        @web_context.repo_param(req),
        @common.number(@web_context.required_param(req, "hook", "webhook")),
        @common.number(@web_context.required_param(req, "delivery", "delivery")),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
  for action in ["ping", "delete"] {
    ctx.post(
      "/repos/:owner/:repo/hooks/:hook/" + action,
      api_handler(req => {
        let actor = api_actor(pool, req, "write")
        let repo = @web_context.repo_param(req)
        let id = @common.number(
          @web_context.required_param(req, "hook", "webhook"),
        )
        if action == "delete" {
          let body = api_body(req, ["version"])
          @webhooks.delete_hook(
            pool,
            actor,
            repo,
            id,
            @common.number(@common.field(body, "version")),
          )
        } else {
          @webhooks.ping(pool, actor, repo, id)
        }
        @v1.Acknowledgement::{ ok: true, }
      }),
    )
  }
})
