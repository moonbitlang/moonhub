///|
async fn run_watch(
  path : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
  merge_request~ : Bool,
) -> Int32 {
  let (result, success, message) = watch(
    () => request(server, token, path, None, allow_http~),
    option(options, "timeout"),
    merge_request~,
  )
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    println(terminal_text(message))
  }
  if success {
    0
  } else {
    1
  }
}

///|
async fn watch(
  read : async () -> Json,
  timeout : String?,
  merge_request~ : Bool,
) -> (Json, Bool, String) {
  let seconds = @string.parse_int64(decimal(timeout.unwrap_or("300"))) catch {
    _ => raise Invalid("--timeout must be between 1 and 86400 seconds")
  }
  guard seconds <= 86400L else {
    raise Invalid("--timeout must be between 1 and 86400 seconds")
  }
  @async.with_timeout(
    seconds.to_int() * 1000,
    () => {
      let mut expected_head = None
      let mut expected_target = None
      while true {
        let result = read()
        if merge_request {
          let (result, checks) : (Json, @v1.MergeChecksResponse) = checked_output(
            result,
          )
          if expected_target is Some(target) && checks.base.reference != target {
            raise StaleWatch("stale_target")
          }
          if expected_head is Some(head) && checks.head.sha.0 != Some(head) {
            raise StaleWatch("stale_head")
          }
          expected_head = checks.head.sha.0
          expected_target = Some(checks.base.reference)
          match checks.merge_readiness {
            Ready => return (result, true, "Merge request is ready.")
            Waiting(code~, ..) =>
              if code == "stale_head" || code == "stale_target" {
                raise StaleWatch(code)
              }
            Blocked(code~, message~) => {
              if code == "stale_head" || code == "stale_target" {
                raise StaleWatch(code)
              }
              return (result, false, code + ": " + message)
            }
          }
        } else {
          let (result, detail) : (Json, @v1.RunDetail) = checked_output(result)
          match detail.run.state {
            Queued | Running =>
              if detail.deployments
                .iter()
                .any(deployment => deployment.state is Pending) {
                return (
                  result, false, "CI run is waiting for deployment approval.",
                )
              }
            Completed(conclusion) => {
              let number = detail.run.identity.number.0
              let label = conclusion.to_string()
              return (
                result,
                conclusion is Success,
                "CI run #\{number}: \{label}",
              )
            }
          }
        }
        @async.sleep(2000)
      }
      raise InvalidResponse
    },
    error=WatchTimedOut,
  )
}
