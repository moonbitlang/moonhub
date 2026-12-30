///|
let github_test_module : @moonback.Module = Module(ctx => {
  ignore(@assembly.install_http(ctx))
  let config = ctx.config()
  ctx.mount(
    "/api/v3",
    App(
      Module(sub => {
        sub.use_(@repo_test.machine_services)
        sub.use_(@repo_test.release_service)
        sub.provide(
          @web_context.pipeline_results_key,
          @results.Service::new(sub.require(@web_context.config_db_pool)),
        )
        sub.provide(
          @web_context.release_origin_key,
          config.get_custom(@web_context.release_origin_key).unwrap_or(""),
        )
        sub.use_(github_api_module)
      }),
      config~,
    ),
  )
  ctx.mount(
    "/api/graphql",
    App(
      Module(sub => {
        sub.use_(@repo_test.machine_services)
        sub.use_(@repo_test.release_service)
        sub.use_(release_graphql_module)
      }),
      config~,
    ),
  )
})
