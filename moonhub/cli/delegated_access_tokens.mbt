///|
async fn issue_repository_access_token(
  matches : @argparse.Matches,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let repo = parse_cli_repo(required(matches, "repo"))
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
  guard result
    is {
      "id": String(id),
      "token": String(issued),
      "repository": String(repository),
      "permission": String(granted),
      "expires_at": String(expires_at),
      ..
    } &&
    repository == repo.path() &&
    granted == permission else {
    raise InvalidResponse
  }
  guard issued.has_prefix("mhr_") else { raise InvalidResponse }
  check_token(issued)
  output.write(issued + "\n")
  if matches.flags.get("json").unwrap_or(false) {
    println(
      (
        {
          "id": id,
          "repository": repository,
          "permission": granted,
          "expires_at": expires_at,
        } : Json).stringify(),
    )
  } else {
    println(
      "Saved token for \{repository}. Expires at \{terminal_text(expires_at)} UTC.",
    )
  }
}
