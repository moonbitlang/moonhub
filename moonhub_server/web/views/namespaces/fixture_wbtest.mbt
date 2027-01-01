///|
let namespace_module : @moonback.Module = Module(ctx => {
  ctx.provide(@web_context.webhook_policy_key, @webhooks.Policy::new())
  ctx.use_(teams_module)
  ctx.use_(org_settings_module)
  ctx.use_(namespaces_module)
})
