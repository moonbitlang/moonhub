///|
struct MachineServices {
  runtime : @runtime.Coordinator
  results : @results.Service
  oidc : @oidc.Service
}

///|
fn test_services(
  pool : @database.Database,
  oidc? : @oidc.OidcIssuer,
  storage? : @storage.Config,
  clock~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> MachineServices {
  {
    runtime: @runtime.Coordinator::new(pool, clock~),
    results: @results.Service::new(pool, storage?, clock~),
    oidc: @oidc.Service::new(pool, oidc?, clock~),
  }
}

///|
let runner_test_module : @moonback.Module = @repo_test.mount(
  "/-/runner-api/v1",
  Module(ctx => {
    let pool = ctx.require(@web_context.config_db_pool)
    ctx.provide(@web_context.pipeline_results_key, @results.Service::new(pool))
    ctx.provide(@web_context.pipeline_oidc_key, @oidc.Service::new(pool))
    ctx.use_(runner_api_module)
  }),
)
