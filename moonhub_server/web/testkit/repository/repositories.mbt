///|
pub async fn with_repository_test_app(
  module_ : @moonback.Module,
  f : async (Int32, @database.Database, String, @web_testkit.TestSessions) -> Unit,
  legacy~ : Bool = false,
  moondiff~ : Bool = false,
  job_git_binary~ : String = "/usr/local/bin/moonhub",
  diff_executor? : @gitops.DiffExecutor,
  release_origin~ : String = "https://moonhub.test",
  git_https_origin~ : String? = None,
  body_read_started? : @async.Semaphore,
) -> Unit {
  @test_support.with_git_test_repo((root, _) => {
    @web_testkit.with_server(
      module_,
      body_read_started?,
      legacy~,
      (port, pool, sessions) => f(port, pool, root, sessions),
      repo_root=root,
      configure=port => {
        let release_origin = if release_origin.is_empty() {
          "http://127.0.0.1:" + port.to_string()
        } else {
          release_origin
        }
        let entries = [
          @moonback.Config::custom(
            @web_context.git_hook_binary_key, job_git_binary,
          ),
          @moonback.Config::custom(
            @web_context.release_origin_key, release_origin,
          ),
          @moonback.Config::custom(
            @web_context.git_https_origin_key, git_https_origin,
          ),
          @moonback.Config::custom(@web_context.diff_enabled_key, moondiff),
        ]
        if diff_executor is Some(executor) {
          entries.push(
            @moonback.Config::custom(@web_context.diff_executor_key, executor),
          )
        } else if moondiff {
          entries.push(
            @moonback.Config::custom(
              @web_context.diff_executor_key,
              test_diff_executor(),
            ),
          )
        }
        entries
      },
    )
  })
}

///|
pub let diff_services : @moonback.Module = Module(ctx => {
  let config = ctx.config()
  ctx.provide(
    @web_context.diff_enabled_key,
    config.get_custom(@web_context.diff_enabled_key).unwrap_or(false),
  )
  ctx.provide(
    @web_context.diff_executor_key,
    config
    .get_custom(@web_context.diff_executor_key)
    .unwrap_or_else(() => test_diff_executor()),
  )
})

///|
pub let release_service : @moonback.Module = Module(ctx => {
  ctx.provide(
    @web_context.release_service_key,
    @releases.Service::new(
      ctx.require(@web_context.config_db_pool),
      ctx.require(@web_context.config_root),
    ),
  )
})

///|
fn test_diff_executor() -> @gitops.DiffExecutor raise {
  @gitops.DiffExecutor::new(
    worker="../_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe",
  )
}

///|
pub let machine_services : @moonback.Module = Module(ctx => {
  let config = ctx.config()
  let pool = @web_testkit.require_config(config, @web_context.config_db_pool)
  ctx.provide(@web_context.config_db_pool, pool)
  ctx.provide(
    @web_context.config_root,
    @web_testkit.require_config(config, @web_context.config_root),
  )
  ctx.provide(
    @web_context.pipeline_coordinator_key,
    @runtime.Coordinator::new(pool),
  )
})

///|
pub fn mount(prefix : String, feature : @moonback.Module) -> @moonback.Module {
  Module(ctx => {
    ignore(@assembly.install_http(ctx))
    ctx.mount(
      prefix,
      App(
        Module(sub => {
          sub.use_(machine_services)
          sub.use_(feature)
        }),
        config=ctx.config(),
      ),
    )
  })
}

///|
pub fn review_coords(
  r : @gitops.Revision,
  generation : Int64,
) -> (String, String) {
  let coords = "base_sha=\{r.base_sha}&head_sha=\{r.source_sha}&target=\{@web_context.url_escape_path(r.target_branch)}&target_sha=\{r.target_sha}"
  (coords, coords + "&check_generation=\{generation}")
}

///|
pub fn escaped_coords(value : String) -> String {
  value.replace_all(old="&", new="&amp;")
}
