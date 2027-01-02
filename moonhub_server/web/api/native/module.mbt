///|
pub let api_module : @moonback.Module = Module(ctx => {
  ctx.use_(routes_module)
  ctx.use_(webhooks_api_module)
  ctx.use_(mirrors_api_module)
  ctx.use_(native_releases_api_module)
  ctx.use_(schedules_api_module)
  ctx.use_(repositories_api_module)
  ctx.use_(ssh_keys_api_module)
  ctx.use_(orgs_api_module)
  ctx.use_(orgs_cas_api_module)
})
