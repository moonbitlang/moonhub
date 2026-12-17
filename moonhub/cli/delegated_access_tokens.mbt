///|
/// Intentionally omit ToJson so only the metadata can be printed directly.
priv struct RepositoryToken(String)

///|
impl @json.FromJson for RepositoryToken with fn from_json(json, path) {
  let token : String = @json.FromJson::from_json(json, path)
  guard token.has_prefix("mhr_") else {
    raise path.error("expected a repository token")
  }
  RepositoryToken(token)
}

///|
fn token_command() -> @argparse.Command {
  @argparse.Command(
    "create",
    about=(
      #|Write a short-lived repository token to a new private file.
      #|Example: moonhub auth token create -R owner/demo --name review --permission read --minutes 60 --output review.token
    ),
    options=[
      repo_option(required=true),
      @argparse.OptionArg(
        "name",
        about="Token name for the account's token list.",
        required=true,
      ),
      @argparse.OptionArg("permission", about="read or write.", required=true),
      @argparse.OptionArg(
        "minutes",
        about="Lifetime from 1 to 1440 minutes.",
        required=true,
      ),
      @argparse.OptionArg(
        "output",
        about="New path to write the token; permissions are 0600.",
        required=true,
      ),
    ],
  )
}

///|
async fn issue_repository_access_token(
  options : @argparse.Matches,
  allow_http~ : Bool,
) -> Unit {
  let repo = parse_cli_repo(required(options, "repo"))
  let name = required(options, "name")
  let permission = required(options, "permission")
  guard permission is ("read" | "write") else {
    raise Invalid("--permission must be read or write")
  }
  let minutes = decimal(required(options, "minutes"))
  guard minutes.length() <= 4 && @string.parse_int64(minutes) <= 1440L else {
    raise Invalid("--minutes must be between 1 and 1440")
  }
  let path = required(options, "output")
  let (server, token) = credentials(options, allow_http)
  let output = @fs.open(
    path,
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
  ) catch {
    err if @async.is_being_cancelled() => raise err
    _ =>
      raise Invalid(
        "cannot create --output file; choose a new path in a writable directory",
      )
  }
  defer output.close()
  errdefer (@fs.remove(path) catch { _ => () })
  let result = request(
    server,
    token,
    "/repos/" + repo.path() + "/access-tokens",
    Some({ "name": name, "permission": permission, "minutes": minutes }),
    allow_http~,
  )
  let issued : @v1.IssuedRepositoryToken[RepositoryToken] = decode_response(
    result,
  )
  guard issued.repository == repo.path() &&
    issued.permission == @v1.RepositoryTokenPermission::parse(permission) else {
    raise InvalidResponse
  }
  check_token(issued.token.0)
  output.write(issued.token.0 + "\n")
  let metadata : @v1.RepositoryTokenMetadata = {
    id: issued.id,
    repository: issued.repository,
    permission: issued.permission,
    expires_at: issued.expires_at,
  }
  if options.flags.get("json").unwrap_or(false) {
    println(OutputPolicy::TokenMetadata(metadata).prepare().stringify())
  } else {
    println(
      "Saved token for \{metadata.repository}. Expires at \{terminal_text(metadata.expires_at)} UTC.",
    )
  }
}
