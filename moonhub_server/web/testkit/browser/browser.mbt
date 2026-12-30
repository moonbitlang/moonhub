///|
pub fn browser_app_module(
  index : @moonback.Module,
  browser : @moonback.Module,
) -> @moonback.Module {
  Module(ctx => {
    let config = ctx.config()
    ctx.mount(
      "/\{@domain.PUBLIC_ASSETS_OWNER}",
      App(@assembly.assets_module, config~),
    )
    ctx.mount(
      "/",
      App(
        Module(ctx => {
          ctx.use_(@assembly.browser_resources_module)
          let asset_path_map = ctx.require(@web_context.asset_paths_key)
          let root = ctx.require(@web_context.config_root)
          ctx.provide(
            @web_context.diff_executor_key,
            @gitops.DiffExecutor::new(),
          )
          ctx.provide(@web_context.diff_enabled_key, false)
          ctx.provide(@web_context.tree_history_key, @gitops.TreeHistory::new())
          // The read-only browser fixture supplies the same app-scoped release
          // dependency as production, with a disposable public repository catalog.
          let pool = @web_testkit.require_config(
            config, @web_context.config_db_pool,
          )
          let repositories = @gitops.list_repositories(root)
          @web_testkit.seed_browser_catalog(pool, repositories)
          ctx.provide(
            @web_context.release_service_key,
            @releases.Service::new(pool, root),
          )
          ctx.provide(@web_context.config_db_pool, pool)
          ctx.provide(@web_context.browser_access_key, {
            repositories: _ => @gitops.list_repositories(root),
            personal_owner: _ => None,
            clone_url: _ => None,
            manager: (_, _) => false,
            commit_pull_requests: (_, _) => Map([]),
            repository_open_counts: (_, _) => (0L, 0L),
          })
          ctx.add_middleware(@web_context.app_error_middleware(asset_path_map))
          ctx.use_(index)
          ctx.provide(@web_context.git_https_origin_key, None)
          ctx.use_(browser)
        }),
        config~,
      ),
    )
  })
}

///|
pub async fn rendered_commit_page(port : Int32) -> String {
  let commits = @gitops.list_commits(
    "\{@web_testkit.test_repo_root}/alice/demo.git",
    "master",
  )
  let (response, body) = @http.get(
    "http://127.0.0.1:\{port}/alice/demo/commit/\{commits[0].hash}",
  )
  assert_eq(response.code, 200)
  body.text()
}
