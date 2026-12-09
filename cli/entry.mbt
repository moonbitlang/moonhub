///|
const TIMEOUT_MESSAGE : String = "API request timed out; check --server and network connectivity. Mutations are not retried automatically."

///|
const REQUEST_FAILED_MESSAGE : String = "CLI request failed; check --server connectivity and any input file paths/permissions. Run auth status --json to check authentication."

///|
const WATCH_TIMEOUT_MESSAGE : String = "Timed out waiting for the result."

///|
const STALE_WATCH_MESSAGE : String = "The merge request version changed while waiting. Read the new version before continuing."

///|
async fn print_json_error(err : Error) -> Int32 {
  let (code, message, status, exit_code) = match err {
    Invalid(message) => ("invalid_input", message, None, 2)
    InvalidResponse =>
      ("invalid_response", "invalid API JSON response", None, 1)
    InvalidHttpResponse(status) =>
      ("invalid_response", "invalid API JSON response", Some(status), 1)
    TimedOut => ("timeout", TIMEOUT_MESSAGE, None, 1)
    WatchTimedOut => ("watch_timeout", WATCH_TIMEOUT_MESSAGE, None, 1)
    StaleWatchVersion => ("stale_version", STALE_WATCH_MESSAGE, None, 1)
    Rejected(status, code, message) =>
      (code, terminal_text(message), Some(status), 1)
    _ => ("request_failed", REQUEST_FAILED_MESSAGE, None, 1)
  }
  let fields : Map[String, Json] = {
    "code": Json(code),
    "message": Json(message),
  }
  if status is Some(status) {
    fields["status"] = ToJson::to_json(status)
  }
  let payload : Json = { "error": Json(fields) }
  @stdio.stderr.write(payload.stringify() + "\n")
  exit_code
}

///|
/// Run the collaboration client with the same diagnostics and exit codes on
/// native and Wasm entry points. Unexpected failures never print credentials.
pub async fn execute(args : ArrayView[String]) -> Int32 {
  // Parse failures have no Matches object. CLI options do not accept flag-like
  // values as separate arguments, and everything after -- is positional.
  let json = args
    .iter()
    .take_while(arg => arg != "--")
    .any(arg => arg == "--json")
  report_error(json, () => run(args))
}

///|
pub async fn execute_group(
  group : String,
  options : @argparse.Matches,
) -> Int32 {
  report_error(options.flags.get("json").unwrap_or(false), () => {
    run_client(group, options, options)
  })
}

///|
pub async fn report_parse_error(args : ArrayView[String], err : Error) -> Int32 {
  let json = args
    .iter()
    .take_while(arg => arg != "--")
    .any(arg => arg == "--json")
  report_error(json, () => raise Invalid(contextual_help(err.to_string())))
}

///|
async fn report_error(json : Bool, run : async () -> Int32) -> Int32 {
  run() catch {
    err if json => print_json_error(err)
    Invalid(message) => {
      @stdio.stderr.write("moonhub: \{message}\n")
      2
    }
    InvalidResponse | InvalidHttpResponse(_) => {
      @stdio.stderr.write("moonhub: invalid API JSON response\n")
      1
    }
    TimedOut => {
      @stdio.stderr.write("moonhub: " + TIMEOUT_MESSAGE + "\n")
      1
    }
    WatchTimedOut => {
      @stdio.stderr.write("moonhub: " + WATCH_TIMEOUT_MESSAGE + "\n")
      1
    }
    StaleWatchVersion => {
      @stdio.stderr.write("moonhub: " + STALE_WATCH_MESSAGE + "\n")
      1
    }
    Rejected(status, code, message) => {
      @stdio.stderr.write(
        "moonhub: HTTP \{status}: \{terminal_text(message)}\n",
      )
      match status {
        401 =>
          @stdio.stderr.write(
            "Token may be expired or revoked. Run auth setup --server SERVER, then auth login with a new token.\n",
          )
        403 =>
          @stdio.stderr.write(
            "Check the token's read/write/execute/merge/ssh permission and your repository role. Run auth setup for details.\n",
          )
        404 =>
          @stdio.stderr.write(
            "Check --server, --repo OWNER/NAME and the resource number. Private resources may require additional repository access.\n",
          )
        _ if status == 409 || code == "stale_version" =>
          @stdio.stderr.write(
            "Read the latest view/list --json, inspect the changes and retry with its version, edit_version or state_version.\n",
          )
        _ => ()
      }
      1
    }
    _ => {
      @stdio.stderr.write("moonhub: " + REQUEST_FAILED_MESSAGE + "\n")
      1
    }
  }
}
