///|
pub fn repository_busy_error(err : Error) -> String? {
  match err {
    @domain.ServiceUnavailable(message~) => Some(message)
    @gitops.Failure(message~) if message == @gitops.repository_busy_message =>
      Some(message)
    _ => None
  }
}

///|
// Public errors shared by the collaboration REST and MCP transports.
pub fn client_error(err : Error) -> (Int32, String, String)? {
  match err {
    @domain.Unauthorized(message~) => Some((401, "unauthorized", message))
    @domain.Forbidden(message~) => Some((403, "forbidden", message))
    @domain.NotFound(message~) => Some((404, "not_found", message))
    @domain.BadRequest(message~) => Some((400, "invalid_request", message))
    @domain.StaleVersion(message~) => Some((400, "stale_version", message))
    @domain.ServiceUnavailable(message~) =>
      Some((503, "service_unavailable", message))
    @gitops.DiffFailure(message) => Some((503, "diff_unavailable", message))
    @runtime.Conflict(message) => Some((409, "conflict", message))
    @gitops.Failure(message~) =>
      Some((400, "git_error", @domain.public_merge_block_reason(message)))
    _ => None
  }
}

///|
pub fn app_error_middleware(
  asset_path_map : Map[String, String],
  browser_access? : BrowserAccess,
) -> @moonback.Middleware {
  let open_counts = browser_access.map(access => access.repository_open_counts)
  @web_ui.page_middleware(open_counts?).compose(
    Middleware(next => {
      (req, res) => {
        let committed : Ref[Bool] = { val: false, }
        let tracked = @moonback.Responder((status, headers) => {
          let writer = res.respond(status~, headers~)
          committed.val = true
          writer
        })
        next(req, tracked) catch {
          err => {
            let (status, message) = match err {
              @domain.BadRequest(message~)
              | @domain.StaleVersion(message~)
              | @gitops.Failure(message~) => (400, message)
              @domain.ServiceUnavailable(message~)
              | @gitops.DiffFailure(message) => (503, message)
              @domain.Unauthorized(message~) => (401, message)
              @domain.Forbidden(message~) => (403, message)
              @domain.NotFound(message~) => (404, message)
              _ => {
                println("request failed: \{err}")
                (500, @domain.internal_error_message)
              }
            }
            // A streaming response cannot be replaced once its headers are sent.
            guard !committed.val else { raise err }
            let headers = private_page_headers().to_mut()
            if status == 503 {
              headers.set("Retry-After", "2")
            }
            res.send_html(
              @web_ui.render_error(
                status,
                message,
                asset_path_map,
                current_user=current_user_from_request(req),
              ),
              status~,
              headers~,
            )
          }
        }
      }
    }),
  )
}
