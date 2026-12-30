///|
let mcp_test_module : @moonback.Module = @repo_test.mount(
  "/-/mcp",
  Module(ctx => {
    ctx.provide(allowed_origins_key, [])
    ctx.provide(
      @web_context.config_ssh_addresses,
      @web_testkit.require_config(
        ctx.config(),
        @web_context.config_ssh_addresses,
      ),
    )
    ctx.use_(@repo_test.diff_services)
    ctx.use_(mcp_module)
  }),
)
