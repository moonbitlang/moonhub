///|
let git_test_module : @moonback.Module = Module(ctx => {
  ignore(@assembly.install_http(ctx))
  ctx.use_(@repo_test.machine_services)
  ctx.provide(
    @web_context.git_hook_binary_key,
    @web_testkit.require_config(ctx.config(), @web_context.git_hook_binary_key),
  )
  ctx.use_(git_http_module)
})
