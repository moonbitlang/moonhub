///|
/// GitHub-compatible REST only. Native configuration and execution controls
/// are deliberately absent from this assembly.
pub let github_api_module : @moonback.Module = Module(ctx => {
  ctx.add_middleware(@common.rest_error_middleware(release_handler))
  ctx.use_(job_actions_api_module)
  ctx.use_(github_releases_api_module)
  ctx.use_(github_statuses_api_module)
})

///|
fn github_json_handler(
  handler : async (@moonback.Request) -> Json,
) -> @moonback.Handler {
  release_handler((req, res) => {
    res.send_json(handler(req), headers={ "Cache-Control": "no-store" })
  })
}
