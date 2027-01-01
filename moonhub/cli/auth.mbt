///|
#derive(ToJson, FromJson)
priv struct AuthConfig {
  server : String
  token : String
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
async fn read_credentials() -> (String, String)? {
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
  Some((config.server, config.token))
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
    save_credentials(directory, path, { server, token, }) catch {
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
