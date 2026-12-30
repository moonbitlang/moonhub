///|
let browser_pages : @moonback.Module = Module(ctx => {
  ctx.provide(@web_context.tree_history_key, @gitops.TreeHistory::new())
  ctx.provide(
    @web_context.git_https_origin_key,
    ctx.config().get_custom(@web_context.git_https_origin_key).unwrap_or(None),
  )
  ctx.use_(@repo_test.diff_services)
  ctx.use_(@repo_test.release_service)
  ctx.use_(index_module)
  ctx.use_(repo_browser_module)
})

///|
let read_only_browser : @moonback.Module = @browser_test.browser_app_module(
  index_module, repo_browser_module,
)

///|
let management_pages : @moonback.Module = Module(ctx => {
  let config = ctx.config()
  if config.get_custom(@web_context.config_repo_import) is Some(settings) {
    ctx.provide(@web_context.config_repo_import, settings)
  }
  ctx.use_(repositories_module)
})

///|
let workspace_pages : @moonback.Module = Module(ctx => {
  ctx.use_(management_pages)
  ctx.use_(browser_pages)
})

///|
let mirror_pages : @moonback.Module = Module(ctx => {
  ctx.provide(
    @web_context.config_mirror,
    @web_testkit.require_config(ctx.config(), @web_context.config_mirror),
  )
  ctx.use_(mirrors_module)
})

///|
let webhook_pages : @moonback.Module = Module(ctx => {
  ctx.provide(@web_context.webhook_policy_key, @webhooks.Policy::new())
  ctx.use_(webhooks_module)
})

///|
let visibility_pages : @moonback.Module = Module(ctx => {
  ctx.use_(danger_zone_module)
  ctx.use_(browser_pages)
})
