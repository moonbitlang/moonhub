///|
fn api_command() -> @argparse.Command {
  @argparse.Command(
    "api",
    arg_required_else_help=true,
    about=(
      #|Call the configured MoonHub JSON REST API.
      #|In Git Bash on Windows, prefix the command with MSYS_NO_PATHCONV=1 to preserve /user.
      #|Example: moonhub api GET /user
    ),
    positionals=[
      @argparse.PositionArg(
        "method",
        num_args=@argparse.ValueRange::single(),
        about="GET, POST, PATCH or DELETE.",
      ),
      @argparse.PositionArg(
        "api-path",
        num_args=@argparse.ValueRange::single(),
        about="Path below /-/api/v1, starting with /, with an optional query.",
      ),
    ],
    options=[
      @argparse.OptionArg(
        "input",
        about="UTF-8 file containing the JSON request body (up to 16 MiB).",
        conflicts_with=["field"],
      ),
      @argparse.OptionArg(
        "field",
        about="Set a string field in the JSON request body (KEY=VALUE, repeatable).",
        action=Append,
        conflicts_with=["input"],
      ),
    ],
  )
}

///|
fn validate_api_target(target : String) -> Unit raise CliError {
  let invalid = Invalid(
    "API path must start with / and stay below /-/api/v1. Percent-encode spaces and other URL characters.",
  )
  guard target.has_prefix("/") &&
    target
    .iter()
    .all(ch => {
      ch.is_ascii_digit() ||
      ch.is_ascii_alphabetic() ||
      "-._~!$&'()*+,;=:@/?%[]".contains_char(ch)
    }) else {
    raise invalid
  }
  let path = target.split("?").next().unwrap_or("")
  let decoded = @percent.decode(path) catch { _ => raise invalid }
  // Reject ambiguous paths before a proxy can normalize them outside the API.
  guard !decoded.contains("//") &&
    !decoded
    .iter()
    .any(ch => {
      ch is ('%' | '\\' | '?' | '#' | ';') ||
      ch.to_int() < 32 ||
      ch.to_int() == 127
    }) &&
    !decoded.split("/").any(part => part == "." || part == "..") else {
    raise invalid
  }
  ignore(@percent.decode_to_bytes(target) catch { _ => raise invalid })
}

///|
async fn run_api(
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let verb : @http.RequestMethod = match
    required(options, "method").to_upper() {
    "GET" => Get
    "POST" => Post
    "PATCH" => Patch
    "DELETE" => Delete
    _ => raise Invalid("API method must be GET, POST, PATCH or DELETE")
  }
  let target = required(options, "api-path")
  validate_api_target(target)
  let payload = if options.sources.get("input") is Some(Argv) {
    let file = required(options, "input")
    guard verb != Get else {
      raise Invalid("--input requires POST, PATCH or DELETE")
    }
    let text = read_text_input(file, 16777216L, "--input", ignore_bom=true)
    ignore(
      @json.parse(text) catch {
        _ => raise Invalid("--input must contain valid JSON")
      },
    )
    Some(@utf8.encode(text))
  } else if options.values.get("field") is Some(values) {
    guard verb != Get else {
      raise Invalid("--field requires POST, PATCH or DELETE")
    }
    let fields : Map[String, Json] = Map([])
    for value in values {
      guard value.split_once("=") is Some((key, value)) && !key.is_empty() else {
        raise Invalid("--field must be KEY=VALUE")
      }
      let key = key.to_owned()
      guard !fields.contains(key) else {
        raise Invalid("duplicate --field key")
      }
      fields[key] = Json(value.to_owned())
    }
    Some(@utf8.encode(Json::object(fields).stringify()))
  } else {
    None
  }
  if exchange_api(
      server,
      token,
      verb,
      target,
      payload,
      "application/json",
      allow_http,
      passthrough=true,
    )
    is Some(result) {
    println(result.stringify())
  }
}
