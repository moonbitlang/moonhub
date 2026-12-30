///|
pub fn install_http(ctx : @moonback.ModuleContext) -> @web_context.HttpMetrics {
  let config = ctx.config()
  let metrics = config
    .get_custom(@web_context.http_metrics_key)
    .unwrap_or_else(() => @web_context.HttpMetrics::new())
  ctx.add_middleware(@web_context.http_observability_middleware(metrics))
  ctx.add_middleware(@web_context.http_security_headers_middleware())
  metrics
}

///|
pub let page_middleware : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let browser_access = ctx.require(@web_context.browser_access_key)
  ctx.add_middleware(@web_context.app_error_middleware(assets, browser_access~))
  ctx.add_middleware(@web_context.auth_middleware(pool))
  ctx.add_middleware(@web_context.require_login_middleware())
})

///|
pub let browser_policy : @moonback.Module = Module(ctx => {
  let pool = ctx.require(@web_context.config_db_pool)
  let addresses = ctx.require(@web_context.config_ssh_addresses)
  ctx.provide(@web_context.browser_access_key, {
    repositories: req => {
      @repository.visible_repositories(
        pool,
        @web_context.current_user_from_request(req),
      )
    },
    personal_owner: req => {
      if @web_context.current_user_from_request(req) is Some(actor) {
        @identity.personal_namespace(pool, actor).map(team => team.name_key)
      } else {
        None
      }
    },
    clone_url: repo => {
      @repository.effective_ssh_endpoint(pool, addresses).map(endpoint => {
        endpoint.clone_url(repo)
      })
    },
    manager: (req, repo) => {
      @web_context.current_user_from_request(req) is Some(actor) &&
      @identity.get_team_by_name_key(pool, repo.owner) is Some(team) &&
      @identity.can_manage_team(pool, actor, team.id)
    },
    commit_pull_requests: (scope, shas) => {
      @collaboration.commit_pull_requests(pool, scope, shas).map((_, rows) => {
        rows.map(row => @web_context.CommitPullRequest::{
          number: row.number,
          merged_by: row.merged_by,
        })
      })
    },
    repository_open_counts: (req, repo) => {
      @collaboration.readable_repository_open_counts(
        pool,
        @web_context.current_user_from_request(req),
        repo,
      )
    },
  })
})

///|
pub let assets_module : @moonback.Module = Module(ctx => {
  guard ctx.config().get_custom(@web_context.config_assets_root) is Some(root) else {
    raise @domain.BadRequest(message="missing moonhub.assets_root")
  }
  ctx.add_middleware(@web_assets.static_assets(root~))
})

///|
// Configuration enters at the application boundary. Feature modules consume
// app-scoped dependencies and never reload the manifest or inspect bootstrap config.
pub let browser_resources_module : @moonback.Module = Module(ctx => {
  let config = ctx.config()
  guard config.get_custom(@web_context.config_root) is Some(root) else {
    raise @domain.BadRequest(message="missing moonhub.root")
  }
  guard config.get_custom(@web_context.config_assets_root) is Some(assets_root) else {
    raise @domain.BadRequest(message="missing moonhub.assets_root")
  }
  ctx.provide(@web_context.config_root, root)
  ctx.provide(
    @web_context.asset_paths_key,
    @web_assets.load_entry_to_asset_path_map(assets_root),
  )
})
