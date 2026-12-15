///|
fn repo_command() -> @argparse.Command {
  let reference = @argparse.OptionArg(
    "ref",
    about="Branch, tag or full commit SHA. Defaults to HEAD.",
  )
  @argparse.Command(
    "repo",
    about="Find or create repositories and inspect their contents.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List accessible repositories.
          #|Example: moonhub repo list --namespace owner
        ),
        options=[
          page_option(),
          @argparse.OptionArg("namespace", about="Filter by exact namespace."),
        ],
      ),
      @argparse.Command(
        "create",
        about=(
          #|Create an empty repository and wait briefly for provisioning.
          #|Example: moonhub repo create owner/demo
        ),
        positionals=[
          @argparse.PositionArg(
            "repository",
            num_args=@argparse.ValueRange::single(),
            about="New repository as OWNER/NAME.",
          ),
        ],
        options=[
          @argparse.OptionArg(
            "visibility",
            default_values=["private"],
            about="Repository visibility, private or public.",
          ),
        ],
      ),
      @argparse.Command(
        "view",
        about=(
          #|Show visibility, provisioning state, default branch and SSH clone URL.
          #|Example: moonhub repo view owner/demo
        ),
        positionals=[
          @argparse.PositionArg(
            "repository",
            num_args=@argparse.ValueRange(lower=0, upper=1),
            env="MOONHUB_REPOSITORY",
            about="OWNER/NAME. Defaults to MOONHUB_REPOSITORY or a matching Git origin.",
          ),
        ],
      ),
      @argparse.Command(
        "branches",
        about=(
          #|List repository branches.
          #|Example: moonhub repo branches -R owner/demo
        ),
        options=[repo_option(), page_option()],
      ),
      @argparse.Command(
        "tree",
        about=(
          #|List the root or a directory at a revision.
          #|Example: moonhub repo tree --path src
        ),
        options=[
          repo_option(),
          page_option(),
          reference,
          @argparse.OptionArg("path", about="Repository-relative directory."),
        ],
      ),
      @argparse.Command(
        "file",
        about=(
          #|Read a file at a revision.
          #|Example: moonhub repo file README.md --ref main
        ),
        positionals=[
          @argparse.PositionArg(
            "file-path",
            num_args=@argparse.ValueRange::single(),
            about="Repository-relative file path.",
          ),
        ],
        options=[repo_option(), reference],
      ),
      @argparse.Command(
        "log",
        about=(
          #|List commits from a revision.
          #|Example: moonhub repo log --ref main
        ),
        options=[repo_option(), page_option(), reference],
      ),
    ],
  )
}

///|
async fn run_repository(
  action : String,
  selected : @domain.RepoId?,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Int32 {
  if action == "list" {
    let mut path = "/repos?page=" + decimal(required(options, "page"))
    if options.sources.get("namespace") is Some(Argv) {
      let owner = required(options, "namespace")
      guard @domain.valid_repo_owner(owner) else {
        raise Invalid("--namespace must be an exact namespace name")
      }
      path = path + "&namespace=" + escape(owner)
    }
    let result = request(server, token, path, None, allow_http~)
    if options.flags.get("json").unwrap_or(false) {
      println(result.stringify())
    } else {
      guard result
        is { "items": Array(items), "has_more": True | False as more, .. } else {
        raise InvalidResponse
      }
      for item in items {
        guard item is String(name) else { raise InvalidResponse }
        println(terminal_text(name))
      }
      if more is True {
        println("More results available. Use --page to continue.")
      }
    }
    return 0
  }
  let create = action == "create"
  let repo = match selected {
    Some(repo) => repo
    None => discover_repo(server)
  }
  let path = "/repos/" + repo.path()
  if action is ("branches" | "tree" | "file" | "log") {
    run_repository_content(action, path, options, server, token, allow_http~)
    return 0
  }
  let mut result = if create {
    let visibility = required(options, "visibility")
    guard visibility == "private" || visibility == "public" else {
      raise Invalid("--visibility must be private or public")
    }
    request(
      server,
      token,
      "/repos",
      Some({ "owner": repo.owner, "name": repo.name, "visibility": visibility }),
      allow_http~,
    )
  } else {
    request(server, token, path, None, allow_http~)
  }
  if create {
    // Retain the last observed state if the polling deadline expires.
    ignore(
      @async.with_timeout_opt(30000, () => {
        while result is { "state": String("pending" | "running"), .. } {
          @async.sleep(1000)
          result = request(server, token, path, None, allow_http~)
        }
      }),
    )
  }
  guard result
    is {
      "state": String("ready" | "pending" | "running" | "failed" as state),
      ..
    } else {
    raise InvalidResponse
  }
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    render_repository(result, server, repo, state, create)
  }
  if create && state == "failed" {
    1
  } else {
    0
  }
}

///|
// The next steps include server-supplied values and IPv6 bracket syntax.
fn shell_argument(value : String) -> String {
  "'" + value.replace_all(old="'", new="'\\''") + "'"
}

///|
fn render_repository(
  json : Json,
  server : String,
  repo : @domain.RepoId,
  state : String,
  create : Bool,
) -> Unit raise CliError {
  guard json
    is { "full_name": String(full_name), "visibility": String(visibility), .. } else {
    raise InvalidResponse
  }
  let name = terminal_text(full_name)
  let visibility = terminal_text(visibility)
  if create && state == "ready" {
    println("Created \{name} (\{visibility}).")
  } else {
    println("\{name}\t\{visibility}\t\{state}")
  }
  let branch = match json {
    { "default_branch": String(branch), .. } => Some(terminal_text(branch))
    _ => None
  }
  if branch is Some(branch) {
    println("Default branch: \{branch}")
  }
  let clone_url = match json {
    { "clone_url": String(url), .. } => Some(terminal_text(url))
    _ => None
  }
  match clone_url {
    Some(url) => println("Clone URL: \{url}")
    None =>
      println(
        "Clone URL unavailable: a site administrator must configure the SSH address.",
      )
  }
  match state {
    "ready" if create && clone_url is Some(url) => {
      let refspec = branch
        .map(branch => "HEAD:refs/heads/" + branch)
        .unwrap_or("HEAD")
      println(
        "Next:\n  git remote add origin \{shell_argument(url)}\n  git push -u origin \{shell_argument(refspec)}",
      )
    }
    "ready" => ()
    "failed" =>
      println(
        "Creation failed. Retry or discard it at \{server}/\{repo.owner}/-/repositories/\{repo.name}/status",
      )
    _ =>
      println("Still provisioning. Check again with: moonhub repo view \{name}")
  }
}

///|
fn explicit_repo(options : @argparse.Matches) -> @domain.RepoId? raise CliError {
  match (options.values.get("repository"), options.values.get("repo")) {
    (Some([name]), _) => Some(parse_cli_repo(name, label="repository"))
    (_, Some([name])) => Some(parse_cli_repo(name))
    _ => None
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
  raise Invalid(
    "Specify OWNER/NAME or set MOONHUB_REPOSITORY outside a matching Git checkout",
  )
}
