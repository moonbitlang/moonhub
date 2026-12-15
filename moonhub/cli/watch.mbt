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
      let mut expected_version = None
      while true {
        let result = read()
        if merge_request {
          guard result is { "version": String(version), .. } else {
            raise InvalidResponse
          }
          if expected_version is Some(expected) && version != expected {
            raise StaleWatchVersion
          }
          expected_version = Some(version)
          match result {
            { "merge_readiness": { "status": String("ready"), .. }, .. } =>
              return (result, true, "Merge request is ready.")
            { "merge_readiness": { "status": String("waiting"), .. }, .. } => ()
            {
              "merge_readiness": {
                "status": String("blocked"),
                "code": String(code),
                "message": String(message),
                ..
              },
              ..
            } => {
              if code == "stale_version" {
                raise StaleWatchVersion
              }
              return (result, false, code + ": " + message)
            }
            _ => raise InvalidResponse
          }
        } else {
          match result {
            {
              "run": { "status": String("queued" | "running"), .. },
              "deployments": Array(deployments),
              ..
            } if deployments
              .iter()
              .any(deployment => {
                deployment is { "state": String("pending"), .. }
              }) =>
              return (
                result, false, "CI run is waiting for deployment approval.",
              )
            { "run": { "status": String("queued" | "running"), .. }, .. } => ()
            {
              "run": {
                "status": String("completed"),
                "number": String(number),
                "conclusion": String(conclusion),
                ..
              },
              ..
            } if !conclusion.is_empty() =>
              return (
                result,
                conclusion == "success",
                "CI run #\{number}: \{conclusion}",
              )
            _ => raise InvalidResponse
          }
        }
        @async.sleep(2000)
      }
      raise InvalidResponse
    },
    error=WatchTimedOut,
  )
}
