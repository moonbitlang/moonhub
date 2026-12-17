///|
let schedules_api_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  ctx.get(
    "/repos/:owner/:repo/schedules",
    api_handler(req => {
      let (enabled, error) = @pipeline.scheduled_runs_status(
        pool,
        api_actor(pool, req, "read"),
        @web_context.repo_param(req),
      )
      @v1.Schedule::{ enabled, last_error: Nullable(@dto.nonempty(error)), }
    }),
  )
  ctx.post(
    "/repos/:owner/:repo/schedules",
    api_handler(req => {
      let actor = api_actor(pool, req, "execute")
      let body = api_body(req, ["enabled"])
      @pipeline.set_scheduled_runs(
        pool,
        root,
        actor,
        @web_context.repo_param(req),
        @common.bool_field(body, "enabled", false),
      )
      @v1.Acknowledgement::{ ok: true, }
    }),
  )
})
