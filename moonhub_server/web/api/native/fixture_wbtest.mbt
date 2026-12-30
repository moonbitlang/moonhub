///|
let native_test_module : @moonback.Module = @repo_test.mount(
  "/-/api/v1",
  Module(ctx => {
    let config = ctx.config()
    ctx.provide(
      @web_context.git_hook_binary_key,
      config
      .get_custom(@web_context.git_hook_binary_key)
      .unwrap_or("/usr/local/bin/moonhub"),
    )
    ctx.provide(
      @web_context.config_ssh_addresses,
      @web_testkit.require_config(config, @web_context.config_ssh_addresses),
    )
    ctx.provide(
      @web_context.config_mirror,
      @web_testkit.require_config(config, @web_context.config_mirror),
    )
    ctx.provide(@web_context.webhook_policy_key, @webhooks.Policy::new())
    ctx.use_(@repo_test.diff_services)
    ctx.use_(@repo_test.release_service)
    ctx.use_(api_module)
  }),
)
