///|
/// GitHub-compatible REST only. Native configuration and execution controls
/// are deliberately absent from this assembly.
pub let github_api_module : @moonback.Module = Module(ctx => {
  ctx.add_middleware(rest_error_middleware(github=true))
  ctx.use_(job_actions_api_module)
  ctx.use_(github_releases_api_module)
})

///|
fn github_json_handler(
  handler : async (@moonback.Request) -> Json,
) -> @moonback.Handler {
  release_handler((req, res) => {
    res.send_json(handler(req), headers={ "Cache-Control": "no-store" })
  })
}

///|
/// Give router misses the same JSON contract as errors in registered routes.
fn rest_error_middleware(github~ : Bool) -> @moonback.Middleware {
  Middleware(next => {
    let handler : @moonback.Handler = (req, res) => {
      let mapped = @moonback.Responder((status, headers) => {
        if status == 404 && headers.get("content-type") is None {
          raise @domain.NotFound(message="Not Found")
        }
        res.respond(status~, headers~)
      })
      next(req, mapped)
    }
    if github {
      release_handler(handler)
    } else {
      native_response_handler(handler)
    }
  })
}
