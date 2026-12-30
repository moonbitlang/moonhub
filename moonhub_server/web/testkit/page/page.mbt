///|
pub fn pages(feature : @moonback.Module) -> @moonback.Module {
  Module(ctx => {
    let metrics = @assembly.install_http(ctx)
    let config = ctx.config()
    ctx.mount(
      "/",
      App(
        Module(sub => {
          sub.provide(@web_context.http_metrics_key, metrics)
          sub.use_(@assembly.browser_resources_module)
          sub.provide(
            @web_context.config_db_pool,
            @web_testkit.require_config(config, @web_context.config_db_pool),
          )
          sub.provide(
            @web_context.config_ssh_addresses,
            @web_testkit.require_config(
              config, @web_context.config_ssh_addresses,
            ),
          )
          sub.use_(@assembly.browser_policy)
          sub.use_(@assembly.page_middleware)
          sub.use_(feature)
        }),
        config~,
      ),
    )
  })
}

///|
pub async fn with_test_app(
  feature : @moonback.Module,
  f : async (Int32, @database.Database, @web_testkit.TestSessions) -> Unit,
  addresses~ : @repository.SshAddressConfig = @repository.no_ssh_address_config,
  repo_root~ : String = @web_testkit.test_repo_root,
  import_config~ : @repository.RepoImportConfig? = None,
  mirror_config~ : @repository.MirrorConfig = @repository.default_mirror_config,
) -> Unit {
  @web_testkit.with_server(
    pages(feature),
    f,
    addresses~,
    repo_root~,
    import_config~,
    mirror_config~,
  )
}
