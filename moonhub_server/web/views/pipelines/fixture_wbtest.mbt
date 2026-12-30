///|
let pipeline_module : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  ctx.provide(
    @web_context.pipeline_coordinator_key,
    @runtime.Coordinator::new(pool),
  )
  ctx.provide(@web_context.pipeline_results_key, @results.Service::new(pool))
  ctx.use_(pipeline_pages_module)
  ctx.use_(repository_secrets_module)
  ctx.use_(repository_variables_module)
  ctx.use_(deployment_environments_module)
})
