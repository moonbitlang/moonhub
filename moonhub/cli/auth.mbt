///|
#derive(ToJson, FromJson)
priv struct AuthConfig {
  server : String
  token : String
  username : String?
}

///|
fn parse_required_permissions(value : String?) -> Array[String] raise CliError {
  guard value is Some(raw) else { return [] }
  let allowed = ["read", "write", "execute", "merge", "ssh", "git:write"]
  let parsed : Array[String] = []
  for part in raw.split(",") {
    for token in part.split(" ") {
      let perm = token.trim().to_owned()
      if perm.is_empty() {
        continue
      }
      guard allowed.contains(perm) else {
        raise Invalid(
          "unknown permission '\{perm}'; choose from read, write, execute, merge, ssh, git:write",
        )
      }
      if !parsed.contains(perm) {
        parsed.push(perm)
      }
    }
  }
  guard !parsed.is_empty() else {
    raise Invalid(
      "--require needs at least one permission (read, write, execute, merge, ssh, git:write)",
    )
  }
  parsed
}

///|
fn auth_command() -> @argparse.Command {
  @argparse.Command(
    "auth",
    about="Set up access tokens, sign in, check identity or sign out.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "setup",
        about=(
          #|Show token setup instructions without signing in.
          #|Example: moonhub auth setup --server https://moonhub.example
        ),
      ),
      @argparse.Command(
        "login",
        about=(
          #|Sign in via browser Device Code flow (default) or verify a --token-file, and save a local login. Windows inherits directory permissions.
          #|Example: moonhub auth login --server https://moonhub.example
        ),
        options=[
          @argparse.OptionArg(
            "scopes",
            about="Comma- or space-separated permissions for Device Code login (default: read,write). Choices: read, write, execute, merge, ssh.",
          ),
          @argparse.OptionArg(
            "expires-days",
            about="Token lifetime in days for Device Code login (1-90, default: 30).",
          ),
          @argparse.OptionArg(
            "device-name",
            about="Device label shown on the browser consent page and in Account > Access tokens (max 64 ASCII chars).",
          ),
          @argparse.OptionArg(
            "require",
            about="Fail unless the token grants these comma-separated permissions (read, write, execute, merge, ssh, git:write).",
          ),
        ],
      ),
      @argparse.Command(
        "status",
        about=(
          #|Check credentials and show the signed-in account and token permissions.
          #|Example: moonhub auth status --json
        ),
        options=[
          @argparse.OptionArg(
            "require",
            about="Fail unless the token grants these comma-separated permissions (read, write, execute, merge, ssh, git:write).",
          ),
        ],
      ),
      @argparse.Command(
        "logout",
        about=(
          #|Delete the local login. Revoke the token separately in account settings.
          #|Example: moonhub auth logout
        ),
      ),
      @argparse.Command(
        "setup-git",
        about=(
          #|Configure Git to use MoonHub credentials for HTTPS operations on the configured server.
          #|Example: moonhub auth setup-git
        ),
      ),
      @argparse.Command(
        "git-credential",
        about=(
          #|Git credential helper that answers `get` using the saved MoonHub login without storing tokens in Git config.
          #|Example: moonhub auth git-credential get
        ),
        positionals=[
          @argparse.PositionArg(
            "operation",
            num_args=@argparse.ValueRange(lower=0, upper=1),
            about="Git credential helper operation (get, store, erase).",
          ),
        ],
      ),
      @argparse.Command(
        "token",
        about="Issue a short-lived token for one repository.",
        arg_required_else_help=true,
        subcommand_required=true,
        subcommands=[token_command()],
      ),
    ],
  )
}

///|
fn setup_instructions(server : String) -> String {
  let transport_option = if server.has_prefix("http://") {
    " --allow-http"
  } else {
    ""
  }
  let token_path = if @async.platform is Windows {
    ".\\moonhub.token"
  } else {
    "/path/to/moonhub.token"
  }
  "Setup:\n" +
  "  1. Sign in to \{server} in your browser.\n" +
  "     Open \{server}/-/settings/tokens (Account > Access tokens).\n" +
  "     Create a token: read for browsing, write for comments/edits, execute for CI, merge for merging, ssh for SSH keys.\n" +
  "     Execute and merge permissions are independent; repository roles still apply.\n" +
  "  2. Copy the token (shown once) to a private file; on Unix: chmod 600 /path/to/moonhub.token.\n" +
  "     On Windows, choose a private directory. Credential files inherit its permissions.\n" +
  "  3. Sign in:\n" +
  "     moonx hackwaly/moonhub/cmd/moonhub@latest auth login --server \{server} --token-file \{token_path}\{transport_option}\n" +
  "     Or omit --token-file for interactive browser Device Code login.\n" +
  "  4. Verify:\n" +
  "     moonx hackwaly/moonhub/cmd/moonhub@latest auth status --json\{transport_option}\n" +
  "With the native executable, use moonhub in place of moonx hackwaly/moonhub/cmd/moonhub@latest."
}

///|
// Windows also treats a single leading slash as absolute, but it depends on
// the current drive. Require a drive root or both parts of a UNC root.
fn windows_config_absolute(value : String) -> Bool {
  let path = value.replace_all(old="\\", new="/")
  if path.length() >= 3 && path[1:3] == ":/" {
    return path.iter().next().unwrap().is_ascii_alphabetic()
  }
  guard path.strip_prefix("//") is Some(rest) &&
    rest.split_once("/") is Some((host, tail)) else {
    return false
  }
  let share = tail.split("/").next().unwrap_or("")
  for part in [host, share] {
    if part.trim().is_empty() ||
      part == "." ||
      part == ".." ||
      part.contains("?") ||
      part.contains(":") {
      return false
    }
  }
  true
}

///|
// On Unix, let the filesystem resolve symlinks before any following "..".
// Path.join would collapse those components before opening the file.
fn credential_child(directory : @path.Path, name : String) -> @path.Path {
  if @async.platform is Windows {
    directory.join(@path.Path(name))
  } else {
    @path.Path(directory.to_string() + "/" + name)
  }
}

///|
fn credential_paths() -> (@path.Path, String) raise CliError {
  let windows = @async.platform is Windows
  let keys = if windows {
    ["XDG_CONFIG_HOME", "LOCALAPPDATA", "USERPROFILE", "APPDATA", "HOME"]
  } else {
    ["XDG_CONFIG_HOME", "HOME"]
  }
  for key in keys {
    guard @env.get_env_var(key) is Some(value) && !value.is_empty() else {
      continue
    }
    let root = @path.Path(value)
    if windows {
      guard windows_config_absolute(value) else {
        raise Invalid(
          "\{key} must be an absolute drive or UNC path including the share",
        )
      }
    } else if !root.is_absolute() {
      raise Invalid("\{key} must name an absolute directory")
    }
    let root = match key {
      "USERPROFILE" => root.join("AppData").join("Local")
      "HOME" => credential_child(root, ".config")
      _ => root
    }
    let directory = credential_child(root, "moonhub")
    return (directory, credential_child(directory, "auth.json").to_string())
  }
  raise Invalid(
    "Set an absolute credential directory using " + keys.join(" or "),
  )
}

///|
async fn credential_directory_exists(directory : @path.Path) -> Bool {
  let kind = @fs.kind(directory.to_string(), follow_symlink=false) catch {
    err if @async.is_being_cancelled() => raise err
    @os_error.OSError(_) as err if err.is_ENOENT() => return false
    _ =>
      raise Invalid(
        "Cannot inspect the local credential directory; check its permissions",
      )
  }
  guard kind is Directory else {
    raise Invalid(
      "Choose a local credential directory. Symlinks, junctions and regular files are unsupported.",
    )
  }
  true
}

///|
async fn read_saved_auth() -> AuthConfig? {
  let (directory, path) = credential_paths()
  if !credential_directory_exists(directory) {
    return None
  }
  let invalid = Invalid(
    "invalid credential file; run auth login --server SERVER --token-file FILE to replace it, or auth logout to clear it",
  )
  let data = try {
    let kind = @fs.kind(path, follow_symlink=false) catch {
      @os_error.OSError(_) as err if err.is_ENOENT() => return None
      err => raise err
    }
    guard kind is Regular && @fs.file_size(path) <= 4096L else { raise invalid }
    @fs.read_file(path).binary()
  } catch {
    err if @async.is_being_cancelled() => raise err
    Invalid(_) as err => raise err
    _ =>
      raise Invalid(
        "Cannot read local credentials; check the config directory and read permissions",
      )
  }
  let config : AuthConfig = @json.from_json(@json.parse(@utf8.decode(data))) catch {
    _ => raise invalid
  }
  Some(config)
}

///|
async fn read_credentials() -> (String, String)? {
  read_saved_auth().map(config => (config.server, config.token))
}

///|
async fn save_credentials(
  directory : @path.Path,
  path : String,
  config : AuthConfig,
) -> Unit {
  let dir = directory.to_string()
  // The directory may have changed while the server verified the token.
  if !credential_directory_exists(directory) {
    @fs.mkdir(dir, recursive=true, permission=0o700)
    guard credential_directory_exists(directory) else {
      raise Invalid("Local credential directory disappeared during login")
    }
  }
  // MoonBit's standard library has no API for setting Windows ACLs.
  // The credential directory and auth.json inherit permissions on Windows.
  if !(@async.platform is Windows) {
    @fs.chmod(dir, 0o700)
  }
  guard @env.rand(16) is Some(random) else {
    raise Invalid("secure randomness unavailable")
  }
  let suffix = StringBuilder()
  for byte in random {
    suffix.write_string(byte.to_int().to_string(radix=16))
  }
  let temporary = credential_child(
    directory,
    "auth.pending." + suffix.to_string(),
  ).to_string()
  let output = @fs.open(
    temporary,
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
    sync=Data,
  )
  errdefer (@fs.remove(temporary) catch { _ => () })
  {
    defer output.close()
    output.write(ToJson::to_json(config).stringify())
  }
  @fs.rename(temporary, path, replace=true)
}

///|
async fn credentials(
  matches : @argparse.Matches,
  allow_http : Bool,
) -> (String, String) {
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
    read_text_input(path, 256L, "--token-file", ignore_bom=true)
    .trim()
    .to_owned()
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
  (server, token)
}

///|
fn parse_server_origin(server : String) -> (String, String)? {
  let (scheme, rest) = if server.strip_prefix("https://") is Some(rest) {
    ("https", rest)
  } else if server.strip_prefix("http://") is Some(rest) {
    ("http", rest)
  } else {
    return None
  }
  let host = rest.split("/").next().unwrap_or("").to_owned()
  guard !host.is_empty() && !host.contains("@") else { return None }
  Some((scheme, host))
}

///|
fn parse_git_credential_input(lines : Array[String]) -> Map[String, String] {
  let attrs : Map[String, String] = Map([])
  for raw in lines {
    let line = raw.trim_end(chars="\r\n").to_owned()
    if line.is_empty() {
      break
    }
    if line.split_once("=") is Some((key, value)) {
      attrs[key.to_owned()] = value.to_owned()
    }
  }
  attrs
}

///|
fn resolve_git_credential_reply(
  attrs : Map[String, String],
  server : String,
  token : String,
  username : String,
) -> String? {
  guard !username.is_empty() &&
    !token.is_empty() &&
    !username.contains("\n") &&
    !username.contains("\r") &&
    !token.contains("\n") &&
    !token.contains("\r") else {
    return None
  }
  guard parse_server_origin(server) is Some((scheme, host)) else { return None }
  let req_protocol = attrs.get("protocol").unwrap_or("").to_lower()
  let req_host = attrs.get("host").unwrap_or("").to_lower()
  guard req_protocol == scheme && req_host == host.to_lower() else {
    return None
  }
  if attrs.get("username") is Some(requested_user) &&
    !requested_user.is_empty() &&
    requested_user != username {
    return None
  }
  Some(
    "protocol=\{scheme}\nhost=\{host}\nusername=\{username}\npassword=\{token}\n",
  )
}

///|
fn git_credential_helper_command(
  executable : String,
  allow_http~ : Bool,
) -> String {
  let quoted = if @async.platform is Windows {
    "\"" + executable.replace_all(old="\"", new="\\\"") + "\""
  } else {
    shell_argument(executable)
  }
  let extra = if allow_http { " --allow-http" } else { "" }
  "!\{quoted}\{extra} auth git-credential"
}

///|
async fn read_git_credential_stdin() -> Array[String] {
  let lines : Array[String] = []
  for i = 0; i < 64; i = i + 1 {
    let line = @stdio.stdin.read_until("\n") catch { _ => None }
    match line {
      None => break
      Some(value) => {
        let trimmed = value.trim_end(chars="\r\n").to_owned()
        if trimmed.is_empty() {
          break
        }
        lines.push(trimmed)
      }
    }
  }
  lines
}

///|
async fn run_git_credential(
  options : @argparse.Matches,
  allow_http~ : Bool,
) -> Unit {
  let operation = options.values
    .get("operation")
    .bind(values => values.get(0))
    .unwrap_or("")
  if operation != "get" {
    return
  }
  let lines = read_git_credential_stdin()
  let attrs = parse_git_credential_input(lines)
  let saved = read_saved_auth() catch { _ => return }
  let env_token = @env.get_env_var("MOONHUB_TOKEN").filter(value => {
    !value.is_empty()
  })
  let configured_server = option(options, "server").unwrap_or(
    saved.map(cfg => cfg.server).unwrap_or(""),
  )
  if configured_server.is_empty() {
    return
  }
  let allow_http = allow_http ||
    (
      configured_server.has_prefix("http://") &&
      attrs.get("protocol") == Some("http")
    )
  let server = validate_server(configured_server, allow_http) catch {
    _ => return
  }
  let token = env_token.unwrap_or(
    saved
    .filter(cfg => cfg.server == server)
    .map(cfg => cfg.token)
    .unwrap_or(""),
  )
  if token.is_empty() {
    return
  }
  // Check origin match before hitting the network for legacy configs without a saved username.
  guard parse_server_origin(server) is Some((scheme, host)) else { return }
  guard attrs.get("protocol").unwrap_or("").to_lower() == scheme &&
    attrs.get("host").unwrap_or("").to_lower() == host.to_lower() else {
    return
  }
  let username = match
    saved
    .filter(cfg => cfg.server == server && cfg.token == token)
    .bind(cfg => cfg.username)
    .filter(name => !name.is_empty()) {
    Some(name) => name
    None => {
      let user_resp = request(server, token, "/user", None, allow_http~) catch {
        _ => return
      }
      let (_, account) : (Json, @v1.CurrentUserResponse) = checked_output(
        user_resp,
      ) catch {
        _ => return
      }
      account.username
    }
  }
  if resolve_git_credential_reply(attrs, server, token, username) is Some(reply) {
    @stdio.stdout.write(reply)
  }
}

///|
async fn run_setup_git(options : @argparse.Matches, allow_http~ : Bool) -> Unit {
  let saved = read_saved_auth()
  let configured_server = option(options, "server").unwrap_or(
    saved.map(cfg => cfg.server).unwrap_or(""),
  )
  guard !configured_server.is_empty() else {
    raise Invalid(
      "No MoonHub server configured. Sign in with `moonhub auth login --server SERVER` first.",
    )
  }
  let server = validate_server(configured_server, allow_http)
  guard parse_server_origin(server) is Some((scheme, host)) else {
    raise Invalid("invalid MoonHub server origin: \{server}")
  }
  let origin = "\{scheme}://\{host}"
  let raw_exe = @env.args().get(0).unwrap_or("moonhub")
  let executable = if raw_exe.contains("/") || raw_exe.contains("\\") {
    @fs.realpath(raw_exe) catch {
      _ => raw_exe
    }
  } else {
    raw_exe
  }
  let helper = git_credential_helper_command(
    executable,
    allow_http=scheme == "http",
  )
  let key = "credential.\{origin}.helper"
  // Ignore exit code 5 when no previous helper was configured for this origin.
  let (unset_status, _, _) = @process.collect_output("git", [
    "config", "--global", "--unset-all", key,
  ]) catch {
    err if @async.is_being_cancelled() => raise err
    _ => raise Invalid("Failed to run `git config`; ensure Git is installed.")
  }
  guard unset_status == 0 || unset_status == 5 else {
    raise Invalid(
      "Failed to clear existing Git credential helper for \{origin}.",
    )
  }
  ignore(
    local_git(
      ["config", "--global", "--add", key, ""],
      "Failed to configure Git credential helper for \{origin}.",
    ),
  )
  ignore(
    local_git(
      ["config", "--global", "--add", key, helper],
      "Failed to configure Git credential helper for \{origin}.",
    ),
  )
  println("Configured Git HTTPS credential helper for \{origin}.")
}

///|
async fn run_auth(
  action : String,
  options : @argparse.Matches,
  allow_http~ : Bool,
) -> Unit {
  if action == "setup" {
    let server = if option(options, "server") is Some(value) {
      validate_server(value, allow_http)
    } else {
      "https://your-moonhub-server"
    }
    println(setup_instructions(server))
    return
  }
  if action == "setup-git" {
    run_setup_git(options, allow_http~)
    return
  }
  if action == "git-credential" {
    run_git_credential(options, allow_http~)
    return
  }
  if action == "logout" {
    let (directory, file) = credential_paths()
    if credential_directory_exists(directory) {
      @fs.remove(file, allow_missing=true) catch {
        err if @async.is_being_cancelled() => raise err
        _ =>
          raise Invalid(
            "Cannot remove local credentials; check the config directory and write permissions",
          )
      }
    }
    println("Signed out locally.")
    return
  }
  if action == "token" {
    let (_, create) = options.subcommand.unwrap()
    issue_repository_access_token(create, allow_http~)
    return
  }
  let destination = if action == "login" {
    let (directory, path) = credential_paths()
    ignore(credential_directory_exists(directory))
    Some((directory, path))
  } else {
    None
  }
  let (server, token) = if action == "login" && should_use_device_login(options) {
    device_code_login(options, allow_http)
  } else {
    if action == "login" && has_device_login_options(options) {
      raise Invalid(
        "--scopes, --expires-days and --device-name cannot be used with --token-file",
      )
    }
    credentials(options, allow_http)
  }
  let required_permissions = parse_required_permissions(
    option(options, "require"),
  )
  let user = request(server, token, "/user", None, allow_http~)
  let (user, account) : (Json, @v1.CurrentUserResponse) = checked_output(user)
  guard !account.username.is_empty() else { raise InvalidResponse }
  if !required_permissions.is_empty() {
    guard account.token is Some(info) else {
      raise Invalid(
        "server did not report token permissions; upgrade the server or omit --require",
      )
    }
    let missing = required_permissions.filter(p => !info.permissions.contains(p))
    guard missing.is_empty() else {
      let granted = if info.permissions.is_empty() {
        "none"
      } else {
        info.permissions.join(", ")
      }
      raise Invalid(
        "access token lacks required permission(s): \{missing.join(", ")} (granted: \{granted})",
      )
    }
  }
  if destination is Some((directory, path)) {
    save_credentials(directory, path, {
      server,
      token,
      username: Some(account.username),
    }) catch {
      err if @async.is_being_cancelled() => raise err
      Invalid(_) as err => raise err
      _ =>
        raise Invalid(
          "Cannot save local credentials; check the config directory and write permissions",
        )
    }
  }
  if options.flags.get("json").unwrap_or(false) {
    println(user.stringify())
  } else {
    println(
      "Signed in to \{server} as \{terminal_text(account.username)} (account ID \{account.id.0}).",
    )
    if account.token is Some(info) {
      let all_perms = ["read", "write", "execute", "merge", "ssh", "git:write"]
      let missing = all_perms.filter(p => !info.permissions.contains(p))
      let granted = if info.permissions.is_empty() {
        "none"
      } else {
        info.permissions.join(", ")
      }
      if missing.is_empty() {
        println("Token permissions: \{granted}")
      } else {
        println(
          "Token permissions: \{granted} (missing: \{missing.join(", ")})",
        )
      }
      println("Token expires: \{terminal_text(info.expires_at)}")
      if info.repository is Nullable(Some(repo)) {
        println("Token repository: \{terminal_text(repo)}")
      }
    }
    if destination is Some((_, path)) {
      let permissions = if @async.platform is Windows {
        "inherited Windows permissions"
      } else {
        "private permissions"
      }
      println(
        "Credentials saved to \{terminal_text(path)} with \{permissions}.",
      )
      println(
        "Next: moonhub mr list --repo OWNER/NAME (with moonx, keep the same package prefix).",
      )
    }
  }
}
