///|
fn option(matches : @argparse.Matches, name : String) -> String? {
  matches.values
  .get(name)
  .bind(values => values.get(0).filter(value => !value.is_empty()))
}

///|
fn required(
  matches : @argparse.Matches,
  name : String,
) -> String raise CliError {
  option(matches, name).unwrap_or_else(() => {
    raise Invalid("--\{name} is required")
  })
}

///|
// File options share one policy: regular non-symlink files, a bounded size,
// valid UTF-8, and actionable diagnostics without echoing file contents.
async fn read_text_input(
  path : String,
  limit : Int64,
  label : String,
) -> String {
  let bytes = try {
    guard @fs.kind(path, follow_symlink=false) is Regular &&
      @fs.file_size(path) <= limit else {
      raise Invalid("\{label} must be a regular file of at most \{limit} bytes")
    }
    let bytes = @fs.read_file(path).binary()
    guard bytes.length().to_int64() <= limit else {
      raise Invalid("\{label} exceeds \{limit} bytes")
    }
    bytes
  } catch {
    err if @async.is_being_cancelled() => raise err
    Invalid(_) as err => raise err
    _ =>
      raise Invalid(
        "Cannot read \{label}; check the file path and read permissions",
      )
  }
  @utf8.decode(bytes) catch {
    @utf8.Malformed::_ => raise Invalid("\{label} must contain valid UTF-8")
  }
}

///|
async fn read_body(matches : @argparse.Matches) -> String {
  if option(matches, "body-file") is Some(path) {
    read_text_input(path, 16777216L, "--body-file")
  } else {
    ""
  }
}

///|
async fn read_dispatch_inputs(path : String) -> Map[String, Json] {
  let text = read_text_input(path, 65535L, "--inputs-file")
  let value = @json.parse(text) catch {
    (_ : @json.ParseError) =>
      raise Invalid("inputs file must contain valid UTF-8 JSON")
  }
  guard value is Object(inputs) &&
    inputs.length() <= 25 &&
    inputs
    .values()
    .all(value => {
      match value {
        String(_) | True | False | Number(_, ..) => true
        _ => false
      }
    }) else {
    raise Invalid(
      "inputs file must contain an object of at most 25 string, boolean or number values",
    )
  }
  inputs
}

///|
async fn read_variable_value(path : String) -> String {
  let value = read_text_input(path, 49152L, "variable --body-file")
  guard !value.contains("\u{0000}") else {
    raise Invalid("variable value must not contain NUL characters")
  }
  value
}

///|
fn setup_instructions(server : String) -> String {
  let transport_option = if server.has_prefix("http://") {
    " --allow-http"
  } else {
    ""
  }
  "Setup:\n" +
  "  1. Sign in to \{server} in your browser.\n" +
  "     Open \{server}/-/settings/tokens (Account > Access tokens).\n" +
  "     Create a token: read for browsing, write for comments/edits, execute for CI, merge for merging, ssh for SSH keys.\n" +
  "     Execute and merge permissions are independent; repository roles still apply.\n" +
  "  2. Copy the token (shown once) to a private file; on Unix: chmod 600 /path/to/moonhub.token.\n" +
  "  3. Sign in:\n" +
  "     moonx hackwaly/moonhub/cmd/moonhub@latest auth login --server \{server} --token-file /path/to/moonhub.token\{transport_option}\n" +
  "  4. Verify:\n" +
  "     moonx hackwaly/moonhub/cmd/moonhub@latest auth status --json\{transport_option}\n" +
  "With the native executable, use moonhub in place of moonx hackwaly/moonhub/cmd/moonhub@latest."
}

///|
fn credential_file() -> String raise CliError {
  let root = @env.get_env_var("XDG_CONFIG_HOME")
    .filter(value => !value.is_empty())
    .unwrap_or_else(() => @env.get_env_var("HOME").unwrap_or(".") + "/.config")
  guard root.has_prefix("/") else {
    raise Invalid("HOME or XDG_CONFIG_HOME must name an absolute directory")
  }
  root + "/moonhub/auth.json"
}

///|
async fn read_credentials() -> (String, String)? {
  let path = credential_file()
  if !@fs.exists(path) {
    return None
  }
  guard @fs.kind(path, follow_symlink=false) is Regular &&
    @fs.file_size(path) <= 4096L else {
    raise Invalid(
      "invalid credential file; run auth login --server SERVER --token-file FILE to replace it, or auth logout to clear it",
    )
  }
  let json = @json.parse(@fs.read_file(path).text()) catch {
    _ =>
      raise Invalid(
        "invalid credential file; run auth login --server SERVER --token-file FILE to replace it, or auth logout to clear it",
      )
  }
  match json {
    { "server": String(server), "token": String(token), .. } =>
      Some((server, token))
    _ =>
      raise Invalid(
        "invalid credential file; run auth login --server SERVER --token-file FILE to replace it, or auth logout to clear it",
      )
  }
}

///|
pub async fn run(args : ArrayView[String]) -> Int32 {
  // --version also names an observed resource revision on subcommands.
  if args.length() == 1 && args[0] == "--version" {
    println("moonhub \{CLI_VERSION}")
    return 0
  }
  let matches = match
    command().parse_outcome(argv=args, env=@env.get_env_vars()) {
    Parsed(matches) => matches
    Help(text) => {
      println(contextual_help(text))
      return 0
    }
    Version(text) => {
      println(text)
      return 0
    }
    Failed(err) => raise Invalid(contextual_help(err.to_string()))
  }
  guard matches.subcommand is Some((group, group_options)) else { return 2 }
  run_client(group, matches, group_options)
}

///|
async fn run_client(
  group : String,
  matches : @argparse.Matches,
  group_options : @argparse.Matches,
) -> Int32 {
  let (action, options) = group_options.subcommand.unwrap_or(
    ("list", group_options),
  )
  let allow_http = matches.flags.get("allow-http").unwrap_or(false)
  for name in ["server", "token-file"] {
    if matches.sources.get(name) is Some(Argv) && option(matches, name) is None {
      raise Invalid("--\{name} must specify a value")
    }
  }
  if group == "auth" && action == "setup" {
    let server = if option(matches, "server") is Some(value) {
      validate_server(value, allow_http)
    } else {
      "https://your-moonhub-server"
    }
    println(setup_instructions(server))
    return 0
  }
  if group == "auth" && action == "logout" {
    let file = credential_file()
    if @fs.exists(file) {
      @fs.remove(file)
    }
    println("Signed out locally.")
    return 0
  }
  let environment_token = @env.get_env_var("MOONHUB_TOKEN").filter(value => {
    !value.is_empty()
  })
  let saved = if option(matches, "server") is Some(_) &&
    (option(matches, "token-file") is Some(_) || environment_token is Some(_)) {
    None
  } else {
    read_credentials()
  }
  let configured_server = option(matches, "server").unwrap_or(
    saved.map(value => value.0).unwrap_or(""),
  )
  guard !configured_server.is_empty() else {
    raise Invalid(
      "No MoonHub server configured.\n\n" +
      setup_instructions("https://your-moonhub-server"),
    )
  }
  let server = validate_server(configured_server, allow_http)
  let token = if option(matches, "token-file") is Some(path) {
    read_text_input(path, 256L, "--token-file").trim().to_owned()
  } else {
    environment_token.unwrap_or(
      saved
      .filter(value => value.0 == server)
      .map(value => value.1)
      .unwrap_or(""),
    )
  }
  guard !token.is_empty() else {
    raise Invalid(
      "No access token for this MoonHub server.\n\n" +
      setup_instructions(server),
    )
  }
  if group == "auth" && action == "token" {
    guard options.subcommand is Some(("create", token_options)) else {
      raise Invalid("auth token create is required")
    }
    issue_repository_access_token(
      matches,
      token_options,
      server,
      token,
      allow_http~,
    )
    return 0
  }
  if group == "auth" {
    let user = request(server, token, "/user", None, allow_http~)
    if action == "login" {
      let path = credential_file()
      // Derive the parent without string trimming's character-set semantics.
      let directory = path[:path.length() - 10].to_owned()
      if @fs.exists(directory) {
        guard @fs.kind(directory, follow_symlink=false) is Directory else {
          raise Invalid("credential directory must not be a symlink")
        }
      } else {
        @fs.mkdir(directory, recursive=true, permission=0o700)
      }
      @fs.chmod(directory, 0o700)
      guard @env.rand(16) is Some(random) else {
        raise Invalid("secure randomness unavailable")
      }
      let suffix = StringBuilder()
      for byte in random {
        suffix.write_string(byte.to_int().to_string(radix=16))
      }
      let temporary = directory + "/auth.pending." + suffix.to_string()
      errdefer (@fs.remove(temporary) catch { _ => () })
      @fs.write_file(
        temporary,
        (
          { "server": validate_server(server, allow_http), "token": token } :
          Json).stringify(),
        create_mode=CreateNew,
        permission=0o600,
      )
      @fs.rename(temporary, path, replace=true)
    }
    if matches.flags.get("json").unwrap_or(false) {
      println(user.stringify())
    } else {
      match user {
        { "username": String(username), "id": String(id), .. } =>
          println(
            "Signed in to \{server} as \{terminal_text(username)} (account ID \{terminal_text(id)}).",
          )
        _ => raise InvalidResponse
      }
      if action == "login" {
        println(
          "Credentials saved to \{credential_file()} with private permissions.",
        )
        println(
          "Next: moonhub mr list --repo OWNER/NAME (with moonx, keep the same package prefix).",
        )
      }
    }
    return 0
  }
  if group == "api" {
    run_api(group_options, server, token, allow_http~)
    return 0
  }
  if group == "repo" {
    return run_repository(action, matches, options, server, token, allow_http~)
  }
  if group == "ssh-key" {
    return run_ssh_key(action, matches, options, server, token, allow_http~)
  }
  let repo = if group == "inbox" {
    ""
  } else {
    match option(matches, "repo") {
      Some(name) => parse_cli_repo(name).path()
      None => discover_repo(server).path()
    }
  }
  let base = "/repos/" + repo
  if group == "release" {
    run_release(action, base, matches, options, server, token, allow_http~)
    return 0
  }
  if group == "mr" && action == "create" {
    create_cli_merge_request(
      repo,
      base,
      matches,
      options,
      server,
      token,
      allow_http~,
    )
    return 0
  }
  if group == "mr" && action == "checkout" {
    checkout_merge_request(
      repo,
      base,
      matches,
      options,
      server,
      token,
      allow_http~,
    )
    return 0
  }
  if group == "mirror" {
    run_mirror(action, base, matches, options, server, token, allow_http~)
    return 0
  }
  if group == "branch-protection" {
    run_branch_protection(
      action,
      base,
      matches,
      options,
      server,
      token,
      allow_http~,
    )
    return 0
  }
  if group == "attachment" && action == "upload" {
    let path = required(matches, "file")
    guard @fs.kind(path, follow_symlink=false) is Regular &&
      @fs.file_size(path) > 0L &&
      @fs.file_size(path) <= 26214400L else {
      raise Invalid(
        "attachment must be a regular file between 1 byte and 25 MiB",
      )
    }
    let filename = path.split("/").collect().last().unwrap().to_owned()
    let result = request(
      server,
      token,
      "\{base}/attachments?filename=\{escape(filename)}",
      None,
      allow_http~,
      raw_body=@fs.read_file(path).binary(),
    )
    if matches.flags.get("json").unwrap_or(false) {
      println(result.stringify())
    } else {
      guard result is { "markdown": String(markdown), .. } else {
        raise InvalidResponse
      }
      println(terminal_text(markdown))
    }
    return 0
  }
  let id = option(options, "number").map(decimal).unwrap_or("")
  let watch_run = group == "ci" && action == "watch"
  let watch_mr = group == "mr" &&
    action == "checks" &&
    options.flags.get("wait").unwrap_or(false)
  let timeout = option(options, "timeout")
  if watch_run || watch_mr {
    let path = if watch_run {
      "\{base}/runs/\{id}"
    } else {
      "\{base}/mrs/\{id}/checks"
    }
    let (result, success, message) = watch(
      () => request(server, token, path, None, allow_http~),
      timeout,
      merge_request=watch_mr,
    )
    if matches.flags.get("json").unwrap_or(false) {
      println(result.stringify())
    } else {
      println(terminal_text(message))
    }
    return if success { 0 } else { 1 }
  }
  if timeout is Some(_) {
    raise Invalid("--timeout requires mr checks --wait")
  }
  let (path, body) : (String, Json?) = match (group, action) {
    ("variable", "list") => ("\{base}/variables", None)
    ("variable", "set") => {
      let name = required(options, "name")
      let version = required(matches, "version")
      (
        "\{base}/variables/\{escape(name)}",
        Some({
          "value": read_variable_value(required(matches, "body-file")),
          "version": if version == "0" {
            "0"
          } else {
            decimal(version)
          },
        }),
      )
    }
    ("variable", "delete") =>
      (
        "\{base}/variables/\{escape(required(options, "name"))}/delete",
        Some({ "version": decimal(required(matches, "version")) }),
      )
    ("secret", "list") => ("\{base}/secrets", None)
    ("secret", "set") => {
      let name = required(options, "name")
      let version = required(matches, "version")
      let fields : Map[String, Json] = {
        "branch": Json(required(matches, "branch")),
        "workflow": Json(required(matches, "workflow")),
        "version": Json(if version == "0" { "0" } else { decimal(version) }),
      }
      if option(matches, "body-file") is Some(file) {
        fields["value"] = Json(
          read_text_input(file, 16384L, "secret --body-file"),
        )
      }
      ("\{base}/secrets/\{escape(name)}", Some(Json::object(fields)))
    }
    ("secret", "delete") =>
      (
        "\{base}/secrets/\{escape(required(options, "name"))}/delete",
        Some({ "version": decimal(required(matches, "version")) }),
      )
    ("webhook", "list") => ("\{base}/hooks", None)
    ("webhook", "create" | "edit") => {
      let file = required(matches, "body-file")
      let text = read_text_input(file, 65536L, "webhook --body-file")
      let body = @json.parse(text) catch {
        (_ : @json.ParseError) => raise Invalid("invalid webhook JSON file")
      }
      guard body is Object(_) else {
        raise Invalid("webhook JSON object required")
      }
      (
        "\{base}/hooks" + (if action == "edit" { "/\{id}" } else { "" }),
        Some(body),
      )
    }
    ("webhook", "deliveries") =>
      (
        "\{base}/hooks/\{id}/deliveries?page=\{decimal(required(matches,"page"))}",
        None,
      )
    ("webhook", "delivery") =>
      (
        "\{base}/hooks/\{id}/deliveries/\{decimal(required(matches,"delivery"))}",
        None,
      )
    ("webhook", "redeliver") =>
      (
        "\{base}/hooks/\{id}/deliveries/\{decimal(required(matches,"delivery"))}/redeliver",
        Some({}),
      )
    ("webhook", "ping") => ("\{base}/hooks/\{id}/ping", Some({}))
    ("webhook", "delete") =>
      (
        "\{base}/hooks/\{id}/delete",
        Some({ "version": decimal(required(matches, "version")) }),
      )
    ("mr", "list") =>
      (
        "\{base}/mrs?status=\{escape(required(matches, "status"))}&page=\{decimal(required(matches, "page"))}",
        None,
      )
    ("mr", "view") => ("\{base}/mrs/\{id}", None)
    ("mr", "diff") =>
      (
        "\{base}/mrs/\{id}/diff?version=\{decimal(required(matches, "version"))}" +
        option(matches, "commit")
        .map(commit => "&commit=" + escape(commit))
        .unwrap_or("") +
        [
          "format", "file-id", "mode", "ignore-comments", "ignore-tests", "context-lines",
        ]
        .iter()
        .filter_map(name => {
          option(matches, name).map(value => {
            "&" + name.replace(old="-", new="_") + "=" + escape(value)
          })
        })
        .collect()
        .join("") +
        "&page=" +
        decimal(required(matches, "page")),
        None,
      )
    ("mr", "checks") => ("\{base}/mrs/\{id}/checks", None)
    ("mr", "discussions") => {
      let selection = if option(matches, "discussion") is Some(id) {
        "discussion=" + decimal(id)
      } else {
        "filter=" +
        escape(
          if required(matches, "filter") == "unread" {
            "all"
          } else {
            required(matches, "filter")
          },
        )
      }
      (
        "\{base}/mrs/\{id}/discussions?\{selection}&page=\{decimal(required(matches, "page"))}",
        None,
      )
    }
    ("mr", "inline-comment") => {
      let fields : Map[String, Json] = {
        "version": decimal(required(matches, "version")),
        "commit": option(matches, "commit").unwrap_or(""),
        "path": required(matches, "path"),
        "side": required(matches, "side"),
        "start_line": decimal(required(matches, "start-line")),
        "end_line": decimal(
          option(matches, "end-line").unwrap_or(required(matches, "start-line")),
        ),
        "body": read_body(matches),
      }
      for
        key in [
          "document-id", "file-id", "hunk-id", "diff-page", "mode", "ignore-comments",
          "ignore-tests", "context-lines",
        ] {
        if option(matches, key) is Some(value) {
          fields.set(key.replace(old="-", new="_"), Json(value))
        }
      }
      ("\{base}/mrs/\{id}/inline-comment", Some(Json(fields)))
    }
    ("mr", "reply") =>
      (
        "\{base}/mrs/\{id}/reply",
        Some({
          "discussion": decimal(required(matches, "discussion")),
          "body": read_body(matches),
        }),
      )
    ("mr", "resolve-discussion" | "reopen-discussion") =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some({
          "discussion": decimal(required(matches, "discussion")),
          "state_version": decimal(required(matches, "state-version")),
        }),
      )
    ("mr", "edit") => {
      let fields : Map[String, Json] = {
        "edit_version": Json(decimal(required(matches, "edit-version"))),
      }
      if option(matches, "title") is Some(title) {
        fields["title"] = Json(title)
      }
      if option(matches, "body-file") is Some(_) {
        fields["description"] = Json(read_body(matches))
      }
      if option(matches, "target") is Some(target) {
        fields["target"] = Json(target)
      }
      guard fields.length() > 1 else {
        raise Invalid("mr edit requires --title, --body-file or --target")
      }
      ("\{base}/mrs/\{id}/edit", Some(Json::object(fields)))
    }
    ("mr", "delete-comment" | "restore-comment") =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some({
          "comment": decimal(required(matches, "comment")),
          "version": decimal(required(matches, "version")),
        }),
      )
    ("mr", "review" | "comment") =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some({
          "version": decimal(required(matches, "version")),
          "decision": if action == "comment" {
            "comment"
          } else {
            required(matches, "decision")
          },
          "body": read_body(matches),
        }),
      )
    ("mr", "request-review") =>
      (
        "\{base}/mrs/\{id}/request-review",
        Some({
          "version": decimal(required(matches, "version")),
          "reviewer": decimal(required(matches, "reviewer")),
        }),
      )
    ("mr", "queue") =>
      (
        base + "/merge-queue?branch=" + escape(required(matches, "branch")),
        None,
      )
    ("mr", "dequeue") =>
      (
        "\{base}/mrs/\{id}/dequeue",
        Some({ "queue_entry": decimal(required(matches, "queue-entry")) }),
      )
    ("mr", "merge" | "jump-queue") => {
      let fields : Map[String, Json] = {
        "version": Json(decimal(required(matches, "version"))),
      }
      if option(matches, "edit-version") is Some(expected) {
        fields["edit_version"] = Json(decimal(expected))
      }
      ("\{base}/mrs/\{id}/\{action}", Some(Json(fields)))
    }
    ("mr", "approve-checks") =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some({ "version": decimal(required(matches, "version")) }),
      )
    ("mr", "close" | "reopen" | "draft" | "ready") =>
      (
        "\{base}/mrs/\{id}/\{action}",
        Some({ "edit_version": decimal(required(matches, "edit-version")) }),
      )
    ("issue", "list") =>
      (
        "\{base}/issues?status=\{escape(required(matches, "status"))}&page=\{decimal(required(matches, "page"))}",
        None,
      )
    ("issue", "view") => ("\{base}/issues/\{id}", None)
    ("issue", "create") =>
      (
        "\{base}/issues",
        Some({
          "title": required(matches, "title"),
          "description": read_body(matches),
          "assignee": option(matches, "assignee").unwrap_or("0"),
        }),
      )
    ("issue", "comment") =>
      ("\{base}/issues/\{id}/comment", Some({ "body": read_body(matches) }))
    ("issue", "close" | "reopen") =>
      (
        "\{base}/issues/\{id}/\{action}",
        Some({ "edit_version": decimal(required(matches, "edit-version")) }),
      )
    ("issue", "edit") => {
      let fields : Map[String, Json] = {
        "edit_version": Json(decimal(required(matches, "edit-version"))),
      }
      if option(matches, "title") is Some(title) {
        fields.set("title", Json(title))
      }
      if option(matches, "body-file") is Some(_) {
        fields.set("description", Json(read_body(matches)))
      }
      if option(matches, "assignee") is Some(assignee) {
        fields.set("assignee", Json(assignee))
      }
      guard fields.length() > 1 else {
        raise Invalid("issue edit requires --title, --body-file or --assignee")
      }
      ("\{base}/issues/\{id}/edit", Some(Json(fields)))
    }
    ("ci", "list") => ("\{base}/runs", None)
    ("ci", "view") => ("\{base}/runs/\{id}", None)
    ("ci", "logs") =>
      (
        "\{base}/runs/\{id}/logs/\{decimal(required(matches, "attempt"))}?after=\{escape(required(matches, "after"))}",
        None,
      )
    ("ci", "run") => {
      let fields : Map[String, Json] = {
        "branch": Json(required(matches, "branch")),
        "workflow": Json(required(matches, "workflow")),
      }
      if option(matches, "inputs-file") is Some(path) {
        fields["inputs"] = Json(read_dispatch_inputs(path))
      }
      if option(matches, "jobs") is Some(value) {
        fields["jobs"] = ToJson::to_json(
          value.split(",").map(id => id.trim().to_owned()).collect(),
        )
      }
      if option(matches, "runner-group") is Some(value) {
        fields["runner_group"] = Json(value)
      }
      ("\{base}/runs", Some(Json(fields)))
    }
    ("ci", "rerun") =>
      (
        "\{base}/runs/\{id}/rerun",
        Some({ "failed_only": options.flags.get("failed").unwrap_or(false) }),
      )
    ("ci", "cancel") => ("\{base}/runs/\{id}/cancel", Some({}))
    ("inbox", "list") =>
      (
        "/inbox?filter=\{escape(required(matches, "filter"))}&page=\{decimal(required(matches, "page"))}",
        None,
      )
    ("inbox", "read") => ("/inbox/\{id}/read", Some({}))
    _ => raise Invalid("unsupported command")
  }
  let result = request(server, token, path, body, allow_http~)
  if matches.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    render(result)
  }
  0
}

///|
fn render(json : Json) -> Unit {
  match json {
    { "protocol": String("moonhub-diff/1"), .. } => render_structured_diff(json)
    { "patch": String(patch), .. } =>
      println(terminal_text(patch, multiline=true))
    { "chunks": Array(chunks), .. } =>
      for chunk in chunks {
        if chunk is { "text": String(text), .. } {
          println(terminal_text(text, multiline=true))
        }
      }
    { "items": Array(items), .. } =>
      for item in items {
        render(item)
      }
    { "mr": item, .. } | { "issue": item, .. } | { "run": item, .. } => {
      render(item)
      println(json.stringify())
    }
    {
      "number": String(number),
      "title": String(title),
      "status": String(status),
      ..
    } => println("\{number}\t\{status}\t\{terminal_text(title)}")
    {
      "number": String(number),
      "name": String(name),
      "status": String(status),
      ..
    } => println("\{number}\t\{status}\t\{terminal_text(name)}")
    {
      "id": String(id),
      "number": String(number),
      "title": String(title),
      "state": String(state),
      "candidate_sha": String(sha),
      ..
    } => println("\{id}\t!\{number}\t\{state}\t\{terminal_text(title)}\t\{sha}")
    { "title": String(title), "kind": String(kind), .. } =>
      println("\{kind}\t\{terminal_text(title)}")
    _ => println(json.stringify())
  }
}

///|
fn parse_cli_repo(
  name : String,
  label~ : String = "--repo",
) -> @domain.RepoId raise CliError {
  @domain.parse_repo_name(name) catch {
    _ =>
      raise Invalid("\{label} must be OWNER/NAME, for example compiler/moonhub")
  }
}

///|
fn authority_host(authority : StringView) -> String? {
  if authority.has_prefix("[") {
    guard authority.split_once("]") is Some((literal, suffix)) else {
      return None
    }
    if !suffix.is_empty() {
      guard suffix.strip_prefix(":") is Some(port) &&
        !port.is_empty() &&
        port.iter().all(ch => ch.is_ascii_digit()) else {
        return None
      }
    }
    let address = @socket.Addr::parse("\{literal}]:1") catch {
      _ => return None
    }
    guard address.is_ipv6() else { return None }
    Some(address.to_string())
  } else {
    let host = authority.split(":").next().unwrap_or("")
    guard !host.is_empty() else { return None }
    Some(host.to_owned().to_lower())
  }
}

///|
fn remote_repo(remote : String, server : String) -> @domain.RepoId? {
  let authority = server.split("://").nth(1).unwrap_or("")
  guard authority_host(authority) is Some(host) else { return None }
  let (authority, path) = if remote.has_prefix("ssh://") ||
    remote.has_prefix("https://") ||
    remote.has_prefix("http://") {
    let prefix = remote.find("://").unwrap() + 3
    let rest = remote[prefix:]
    guard rest.split_once("/") is Some((remote_authority, repository)) else {
      return None
    }
    (
      remote_authority.split("@").last().unwrap_or(remote_authority).to_owned(),
      repository,
    )
  } else {
    let remote = match remote.split_once("@") {
      Some((user, host_path)) if !user.contains(":") && !user.contains("/") =>
        host_path
      _ => remote[:]
    }
    if remote.has_prefix("[") {
      guard remote.split_once("]:") is Some((literal, path)) else {
        return None
      }
      (literal.to_owned() + "]", path)
    } else {
      guard remote.split_once(":") is Some((authority, path)) else {
        return None
      }
      (authority.to_owned(), path)
    }
  }
  guard authority_host(authority[:]) == Some(host) else { return None }
  Some(@domain.parse_transport_repo(path.to_owned()) catch { _ => return None })
}

///|
async fn discover_repo(server : String) -> @domain.RepoId {
  for key in ["remote.origin.pushurl", "remote.origin.url"] {
    let (code, stdout, _) = @async.with_timeout(5000, () => {
      @process.collect_output("git", ["config", "--get-all", key], extra_env={
        "GIT_TERMINAL_PROMPT": "0",
      })
    }) catch {
      _ => continue
    }
    if code == 0 {
      for line in stdout.text().split("\n") {
        if remote_repo(line.trim().to_owned(), server) is Some(repo) {
          return repo
        }
      }
    }
  }
  raise Invalid("--repo OWNER/NAME is required outside a matching Git checkout")
}

///|
fn render_structured_diff(json : Json) -> Unit {
  match json {
    { "files": Array(files), .. } =>
      for file in files {
        match file {
          {
            "id": String(id),
            "status": String(status),
            "old_path": String(old),
            "new_path": String(new),
            ..
          } => {
            println(terminal_text("\{id}\t\{status}\t\{old} → \{new}"))
            if file is { "path_error": String(message), .. } {
              println(terminal_text("  " + message))
            }
          }
          _ => ()
        }
      }
    { "error": String(error), .. } => println(terminal_text(error))
    { "document": value, .. } => {
      let document : @diff_protocol.Document = @json.from_json(value) catch {
        _ => {
          println(terminal_text(json.stringify()))
          return
        }
      }
      if json
        is {
          "file": {
            "old_path": String(old),
            "new_path": String(new),
            "old_mode": String(old_mode),
            "new_mode": String(new_mode),
            ..
          },
          ..
        } {
        println(
          terminal_text("\{old} → \{new} · mode \{old_mode} → \{new_mode}"),
        )
      }
      println(terminal_text("\{document.status} · \{document.options.mode}"))
      if document.reordered {
        println(
          "Old declaration order: " +
          document.old_order.map(i => i.to_string()).join(" → "),
        )
        println(
          "New declaration order: " +
          document.new_order.map(i => i.to_string()).join(" → "),
        )
      }
      if document.ignore_reason is Some(reason) {
        println(terminal_text("Filtered: \{reason}"))
      }
      if document.old_eol != document.new_eol ||
        document.old_final_newline != document.new_final_newline {
        println(
          terminal_text(
            "Line endings: \{document.old_eol} → \{document.new_eol}; final newline: \{Repr(document.old_final_newline)} → \{Repr(document.new_final_newline)}",
          ),
        )
      }
      for section in document.sections {
        println(
          terminal_text(
            "Declaration \{section.id} (\{section.kind}): \{section.old_context.unwrap_or("∅")} → \{section.new_context.unwrap_or("∅")}",
          ),
        )
        for reason in section.fallbacks {
          println(terminal_text("Fallback: \{reason}"))
        }
        for hunk in section.hunks {
          println(terminal_text("Hunk \{hunk.id}"))
          for row in hunk.rows {
            for (side, line) in [("old", row.old), ("new", row.new)] {
              if line is Some(line) {
                println(
                  terminal_text(
                    "\{side} \{line.number}: \{line.segments.map(s => s.text).join("")}",
                  ),
                )
              }
            }
          }
        }
      }
    }
    _ => println(terminal_text(json.stringify()))
  }
}
