///|
#derive(ToJson, FromJson)
priv struct AuthConfig {
  server : String
  token : String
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
          #|Verify a token and save a private local login.
          #|Example: moonhub auth login --server https://moonhub.example --token-file moonhub.token
        ),
      ),
      @argparse.Command(
        "status",
        about=(
          #|Check credentials and show the signed-in account.
          #|Example: moonhub auth status --json
        ),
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
fn invalid_credential_dir(is_windows : Bool) -> CliError {
  Invalid(
    if is_windows {
      "XDG_CONFIG_HOME, APPDATA, USERPROFILE or HOME must name an absolute directory"
    } else {
      "HOME or XDG_CONFIG_HOME must name an absolute directory"
    },
  )
}

///|
fn select_credential_root(
  is_windows : Bool,
  get_env : (String) -> String?,
) -> (String, Bool) raise CliError {
  let non_empty = (name : String) => {
    get_env(name).filter(value => !value.is_empty())
  }
  match non_empty("XDG_CONFIG_HOME") {
    Some(value) => (value, false)
    None if is_windows =>
      match non_empty("APPDATA") {
        Some(value) => (value, false)
        None =>
          match non_empty("USERPROFILE") {
            Some(value) => (value, true)
            None =>
              match non_empty("HOME") {
                Some(value) => (value, true)
                None => raise invalid_credential_dir(true)
              }
          }
      }
    None =>
      match non_empty("HOME") {
        Some(value) => (value, true)
        None => raise invalid_credential_dir(false)
      }
  }
}

///|
fn is_fully_qualified_windows_path(path : @path.Path) -> Bool {
  match path.normalize().0 {
    ['A'..<='Z' | 'a'..<='z', ':', '\\', ..] => true
    ['\\', '\\', '.' | '?', ..] => false
    ['\\', '\\', ..] => true
    _ => false
  }
}

///|
fn resolve_credential_paths(
  get_env : (String) -> String?,
) -> (@path.Path, @path.Path) raise CliError {
  let is_windows = @async.platform is Windows
  let (base, append_dot_config) = select_credential_root(is_windows, get_env)
  let base_path = @path.Path(base)
  if !is_windows {
    guard base_path.is_absolute() else { raise invalid_credential_dir(false) }
    // Preserve symlink + ".." resolution semantics on Unix instead of lexically normalizing.
    let trimmed = base.trim_end(chars="/").to_owned()
    let root = if append_dot_config { trimmed + "/.config" } else { trimmed }
    let directory = root + "/moonhub"
    return (@path.Path(directory), @path.Path(directory + "/auth.json"))
  }
  guard base_path.is_absolute() && is_fully_qualified_windows_path(base_path) else {
    raise invalid_credential_dir(true)
  }
  let root = if append_dot_config { base_path / ".config" } else { base_path }
  let directory = root / "moonhub"
  (directory, directory / "auth.json")
}

///|
fn credential_paths() -> (@path.Path, @path.Path) raise CliError {
  resolve_credential_paths(@env.get_env_var)
}

///|
async fn read_credentials() -> (String, String)? {
  let (_, path) = credential_paths()
  if !@fs.exists(path.0) {
    return None
  }
  guard @fs.kind(path.0, follow_symlink=false) is Regular &&
    @fs.file_size(path.0) <= 4096L else {
    raise Invalid(
      "invalid credential file; run auth login --server SERVER --token-file FILE to replace it, or auth logout to clear it",
    )
  }
  let config : AuthConfig = @json.from_json(
    @json.parse(@fs.read_file(path.0).text()),
  ) catch {
    _ =>
      raise Invalid(
        "invalid credential file; run auth login --server SERVER --token-file FILE to replace it, or auth logout to clear it",
      )
  }
  Some((config.server, config.token))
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
    let (_, file) = credential_paths()
    if @fs.exists(file.0) {
      @fs.remove(file.0)
    }
    println("Signed out locally.")
    return
  }
  if action == "token" {
    let (_, create) = options.subcommand.unwrap()
    issue_repository_access_token(create, allow_http~)
    return
  }
  let (server, token) = credentials(options, allow_http)
  let user = request(server, token, "/user", None, allow_http~)
  let (user, account) : (Json, @v1.CurrentUserResponse) = checked_output(user)
  guard !account.username.is_empty() else { raise InvalidResponse }
  let mut saved_path = ""
  if action == "login" {
    let (directory, path) = credential_paths()
    saved_path = path.0
    if @fs.exists(directory.0) {
      guard @fs.kind(directory.0, follow_symlink=false) is Directory else {
        raise Invalid("credential directory must not be a symlink")
      }
    } else {
      @fs.mkdir(directory.0, recursive=true, permission=0o700)
    }
    if !(@async.platform is Windows) {
      @fs.chmod(directory.0, 0o700)
    }
    guard @env.rand(16) is Some(random) else {
      raise Invalid("secure randomness unavailable")
    }
    let suffix = StringBuilder()
    for byte in random {
      suffix.write_string(byte.to_int().to_string(radix=16))
    }
    let temporary = "\{directory.0}\{@path.sep}auth.pending.\{suffix}"
    errdefer (@fs.remove(temporary) catch { _ => () })
    @fs.write_file(
      temporary,
      ToJson::to_json(AuthConfig::{
        server: validate_server(server, allow_http),
        token,
      }).stringify(),
      create_mode=CreateNew,
      permission=0o600,
    )
    @fs.rename(temporary, path.0, replace=true)
  }
  if options.flags.get("json").unwrap_or(false) {
    println(user.stringify())
  } else {
    println(
      "Signed in to \{server} as \{terminal_text(account.username)} (account ID \{account.id.0}).",
    )
    if action == "login" {
      if @async.platform is Windows {
        println("Credentials saved to \{saved_path}.")
      } else {
        println("Credentials saved to \{saved_path} with private permissions.")
      }
      println(
        "Next: moonhub mr list --repo OWNER/NAME (with moonx, keep the same package prefix).",
      )
    }
  }
}
