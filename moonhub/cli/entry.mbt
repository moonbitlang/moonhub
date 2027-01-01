///|
let response_too_large_message : String = "API response exceeds the CLI limit of \{RESPONSE_LIMIT_MIB} MiB"

///|
const TIMEOUT_MESSAGE : String = "API request timed out; check --server and network connectivity. Mutations are not retried automatically."

///|
const REQUEST_FAILED_MESSAGE : String = "CLI request failed; check --server connectivity and any input file paths/permissions. Run auth status --json to check authentication."

///|
const WATCH_TIMEOUT_MESSAGE : String = "Timed out waiting for the result."

///|
const STALE_WATCH_MESSAGE : String = "The pull request head or target branch changed. Review it before continuing."

///|
fn cli_error(code : String, message : String, status : Int32?) -> Json {
  match status {
    None => ToJson::to_json(@v1.ErrorResponse::{ error: { code, message, }, })
    Some(status) =>
      ToJson::to_json(@v1.ToolErrorResponse::{
        error: { code, message, status, },
      })
  }
}

///|
async fn print_json_error(err : Error) -> Int32 {
  let (code, message, status, exit_code) = match err {
    Invalid(message) => ("invalid_input", message, None, 2)
    TokenWriteFailed(message) => ("token_write_failed", message, None, 1)
    InvalidResponse =>
      ("invalid_response", "invalid API JSON response", None, 1)
    InvalidHttpResponse(status) =>
      ("invalid_response", "invalid API JSON response", Some(status), 1)
    ResponseTooLarge(status) =>
      ("response_too_large", response_too_large_message, Some(status), 1)
    TimedOut => ("timeout", TIMEOUT_MESSAGE, None, 1)
    WatchTimedOut => ("watch_timeout", WATCH_TIMEOUT_MESSAGE, None, 1)
    StaleWatch(code) => (code, STALE_WATCH_MESSAGE, None, 1)
    Rejected(status, code, message) =>
      (code, terminal_text(message), Some(status), 1)
    _ => ("request_failed", REQUEST_FAILED_MESSAGE, None, 1)
  }
  let payload = cli_error(code, message, status)
  @stdio.stderr.write(payload.stringify() + "\n")
  exit_code
}

///|
/// Run the collaboration client with the same diagnostics and exit codes on
/// native and Wasm entry points. Unexpected failures never print credentials.
pub async fn execute(args : ArrayView[String]) -> Int32 {
  let outcome = command().parse_outcome(argv=args, env=@env.get_env_vars())
  let json = match outcome {
    Parsed(matches) => matches.flags.get("json").unwrap_or(false)
    // There are no matches on a parse error. Stop at the positional separator.
    Failed(_) =>
      args.iter().take_while(arg => arg != "--").any(arg => arg == "--json")
    Help(_) | Version(_) => false
  }
  report_error(json, () => run_outcome(outcome))
}

///|
/// Like execute, but propagate errors to the caller.
pub async fn run(args : ArrayView[String]) -> Int32 {
  run_outcome(command().parse_outcome(argv=args, env=@env.get_env_vars()))
}

///|
async fn run_outcome(outcome : @argparse.ParseOutcome) -> Int32 {
  let matches = match outcome {
    Parsed(matches) => matches
    Help(text) | Version(text) => {
      println(text)
      return 0
    }
    Failed(err) => raise Invalid(err.to_string())
  }
  let (group, command) = matches.subcommand.unwrap()
  let allow_http = matches.flags.get("allow-http").unwrap_or(false)
  // API is itself an action. All other groups require or default a subcommand.
  let (action, options) = command.subcommand.unwrap_or((group, command))
  validate_values(options)
  if group == "auth" {
    run_auth(action, options, allow_http~)
    return 0
  }
  if group == "xet-transfer" {
    return run_xet_transfer(allow_http~)
  }
  if group == "stack" &&
    (
      action == "create" ||
      (action == "restack" && !options.flags.get("push").unwrap_or(false))
    ) {
    return run_stack_local(action, options)
  }
  let selected = explicit_repo(options)
  if group == "repo" && action == "edit" {
    ignore(repository_edit_request(options))
  }
  let (server, token) = credentials(matches, allow_http)
  match group {
    "api" => run_api(options, server, token, allow_http~)
    "org" => run_org(action, options, server, token, allow_http~)
    "repo" =>
      return run_repository(
        action,
        selected,
        options,
        server,
        token,
        allow_http~,
      )
    "ssh-key" => return run_ssh_key(action, options, server, token, allow_http~)
    "inbox" => run_inbox(action, options, server, token, allow_http~)
    _ => {
      let repo = match selected {
        Some(repo) => repo.path()
        None => discover_repo(server).path()
      }
      let base = "/repos/" + repo
      match group {
        "release" =>
          run_release(action, base, options, server, token, allow_http~)
        "mr" => return run_mr(action, repo, options, server, token, allow_http~)
        "stack" =>
          return run_stack(action, repo, options, server, token, allow_http~)
        "mirror" =>
          run_mirror(action, base, options, server, token, allow_http~)
        "branch-protection" =>
          run_branch_protection(
            action,
            base,
            options,
            server,
            token,
            allow_http~,
          )
        "attachment" =>
          upload_attachment(base, options, server, token, allow_http~)
        "issue" => run_issue(action, base, options, server, token, allow_http~)
        "ci" => return run_ci(action, base, options, server, token, allow_http~)
        "webhook" =>
          run_webhook(action, base, options, server, token, allow_http~)
        "collaborator" =>
          run_collaborator(action, base, options, server, token, allow_http~)
        "secret" | "variable" =>
          run_setting(group, action, base, options, server, token, allow_http~)
        _ => raise Invalid("unsupported command")
      }
    }
  }
  0
}

///|
async fn report_error(json : Bool, run : async () -> Int32) -> Int32 {
  run() catch {
    err if @async.is_being_cancelled() => raise err
    err if json => print_json_error(err)
    Invalid(message) => {
      @stdio.stderr.write("moonhub: \{message}\n")
      2
    }
    TokenWriteFailed(message) => {
      @stdio.stderr.write("moonhub: \{message}\n")
      1
    }
    InvalidResponse | InvalidHttpResponse(_) => {
      @stdio.stderr.write("moonhub: invalid API JSON response\n")
      1
    }
    ResponseTooLarge(_) => {
      @stdio.stderr.write("moonhub: " + response_too_large_message + "\n")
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
    StaleWatch(_) => {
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
            "Check --server, the repository name and the resource number. Private resources may require additional repository access.\n",
          )
        _ if status == 409 || code == "stale_version" =>
          @stdio.stderr.write(
            "Read the latest view/list --json, inspect the changes and retry with the observed SHA or concurrency fields.\n",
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
