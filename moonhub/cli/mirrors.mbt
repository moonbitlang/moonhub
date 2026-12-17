///|
fn mirror_command() -> @argparse.Command {
  let id = @argparse.PositionArg(
    "number",
    num_args=@argparse.ValueRange::single(),
    about="Mirror ID from mirror list --json.",
  )
  let version = @argparse.OptionArg(
    "version",
    about="Observed version from mirror view --json. Defaults to a fresh read.",
  )
  let branch = @argparse.OptionArg(
    "branch",
    about="Sync one exact branch and exclude tags.",
  )
  let force_push = @argparse.OptionArg(
    "force-push",
    about="Allow non-fast-forward updates (true or false, full mirrors only).",
  )
  let prune = @argparse.OptionArg(
    "prune",
    about="Delete missing refs (true or false, full mirrors only).",
  )
  @argparse.Command(
    "mirror",
    about="Manage SSH push mirrors as repository owner or administrator.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List push mirrors, sync scopes and statuses.
          #|Example: moonhub mirror list
        ),
        options=[repo_option()],
      ),
      @argparse.Command(
        "create",
        about=(
          #|Create a disabled push mirror.
          #|Example: moonhub mirror create --url git@example.com:owner/demo.git
        ),
        options=[
          repo_option(),
          @argparse.OptionArg(
            "url",
            required=true,
            about="Destination SSH Git URL.",
          ),
          branch,
          force_push,
          prune,
        ],
      ),
      @argparse.Command(
        "view",
        about=(
          #|Show mirror settings, version and sync status.
          #|Example: moonhub mirror view 1
        ),
        positionals=[id],
        options=[repo_option()],
      ),
      @argparse.Command(
        "edit",
        about=(
          #|Update mirror settings, preserving omitted fields.
          #|Example: moonhub mirror edit 1 --branch main --version 2
        ),
        positionals=[id],
        options=[
          repo_option(),
          version,
          @argparse.OptionArg("url", about="Destination SSH Git URL."),
          branch,
          force_push,
          prune,
        ],
        flags=[
          @argparse.FlagArg(
            "all-branches",
            conflicts_with=["branch"],
            about="Return to syncing all branches and tags.",
          ),
        ],
        groups=[
          @argparse.ArgGroup("changes", required=true, args=[
            "url", "branch", "all-branches", "force-push", "prune",
          ]),
        ],
      ),
      @argparse.Command(
        "public-key",
        about=(
          #|Print the public SSH key for write access at the destination.
          #|Example: moonhub mirror public-key 1
        ),
        positionals=[id],
        options=[repo_option()],
      ),
      @argparse.Command(
        "verify-host",
        about=(
          #|Trust the SSH host only if its fingerprint matches exactly.
          #|Example: moonhub mirror verify-host 1 --fingerprint SHA256:EXPECTED
        ),
        positionals=[id],
        options=[
          repo_option(),
          version,
          @argparse.OptionArg(
            "fingerprint",
            required=true,
            about="Expected Ed25519 host fingerprint from a trusted source.",
          ),
        ],
      ),
      @argparse.Command(
        "enable",
        about=(
          #|Enable automatic sync and queue the first transfer.
          #|Example: moonhub mirror enable 1 --version 2
        ),
        positionals=[id],
        options=[repo_option(), version],
      ),
      @argparse.Command(
        "disable",
        about=(
          #|Disable automatic sync.
          #|Example: moonhub mirror disable 1 --version 2
        ),
        positionals=[id],
        options=[repo_option(), version],
      ),
      @argparse.Command(
        "sync",
        about=(
          #|Queue a transfer for an enabled mirror.
          #|Example: moonhub mirror sync 1 --version 2
        ),
        positionals=[id],
        options=[repo_option(), version],
      ),
      @argparse.Command(
        "status",
        about=(
          #|Show the latest sync status and error.
          #|Example: moonhub mirror status 1
        ),
        positionals=[id],
        options=[repo_option()],
      ),
      @argparse.Command(
        "history",
        about=(
          #|List the ten most recent transfer attempts.
          #|Example: moonhub mirror history 1
        ),
        positionals=[id],
        options=[repo_option()],
      ),
      @argparse.Command(
        "delete",
        about=(
          #|Delete the mirror configuration and its dedicated SSH key.
          #|Example: moonhub mirror delete 1 --version 2
        ),
        positionals=[id],
        options=[repo_option(), version],
      ),
    ],
  )
}

///|
fn mirror_flag(
  options : @argparse.Matches,
  name : String,
) -> Bool? raise CliError {
  if options.sources.get(name) is Some(Argv) {
    match required(options, name) {
      "true" => Some(true)
      "false" => Some(false)
      _ => raise Invalid("--\{name} must be true or false")
    }
  } else {
    None
  }
}

///|
fn mirror_branch(
  options : @argparse.Matches,
) -> @v1.Nullable[String]? raise CliError {
  if options.sources.get("branch") is Some(Argv) {
    Some(Nullable(Some(required(options, "branch"))))
  } else if options.flags.get("all-branches").unwrap_or(false) {
    Some(Nullable(None))
  } else {
    None
  }
}

///|
// Confirmation trusts the entire scan. Never accept a matching key alongside
// an unrecognized one, or advance to a newer version during verification.
fn mirror_confirmation(
  mirror : @v1.Mirror,
  version : String,
  expected : String,
) -> Json raise CliError {
  guard mirror.host_check.0 is Some(check) &&
    mirror.version.0.to_string() == version &&
    !check.challenge.is_empty() else {
    raise InvalidResponse
  }
  guard check.fingerprints is [fingerprint] && fingerprint == expected else {
    raise Invalid("SSH host fingerprint mismatch. Host trust was not changed.")
  }
  ToJson::to_json(@v1.ConfirmMirrorHost::{
    version: mirror.version,
    challenge: check.challenge,
  })
}

///|
async fn run_mirror(
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let path = if action is ("list" | "create") {
    base + "/mirrors"
  } else {
    base + "/mirrors/" + decimal(required(options, "number"))
  }
  let result = match action {
    "list" | "view" | "status" | "public-key" =>
      request(server, token, path, None, allow_http~)
    "history" => request(server, token, path + "/history", None, allow_http~)
    "create" =>
      request(
        server,
        token,
        path,
        Some(
          ToJson::to_json(@v1.CreateMirror::{
            url: required(options, "url"),
            branch: mirror_branch(options),
            active: None,
            force_push: mirror_flag(options, "force-push"),
            prune: mirror_flag(options, "prune"),
          }),
        ),
        allow_http~,
      )
    _ => {
      let version = if options.sources.get("version") is Some(Argv) {
        contract_option(options, "version")
      } else {
        let current : @v1.Mirror = decode_response(
          request(server, token, path, None, allow_http~),
        )
        current.version
      }
      let body = ToJson::to_json(@v1.VersionRequest::{ version, })
      match action {
        "verify-host" => {
          let expected = required(options, "fingerprint")
          let scan = request(
            server,
            token,
            path + "/initialize-host",
            Some(body),
            allow_http~,
          )
          let confirmation = mirror_confirmation(
            decode_response(scan),
            version.0.to_string(),
            expected,
          )
          request(
            server,
            token,
            path + "/confirm-host",
            Some(confirmation),
            allow_http~,
          )
        }
        "sync" | "delete" =>
          request(server, token, path + "/" + action, Some(body), allow_http~)
        "edit" | "enable" | "disable" => {
          let input : @v1.EditMirror = {
            version,
            url: option(options, "url"),
            branch: mirror_branch(options),
            active: if action == "edit" {
              None
            } else {
              Some(action == "enable")
            },
            force_push: mirror_flag(options, "force-push"),
            prune: mirror_flag(options, "prune"),
          }
          guard @v1.WriteRequest::validate(input) else {
            raise Invalid("at least one mirror setting required")
          }
          request(
            server,
            token,
            path,
            Some(ToJson::to_json(input)),
            allow_http~,
          )
        }
        _ => raise Invalid("unknown mirror command")
      }
    }
  }
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "delete" => {
      require_acknowledgement(result)
      if !json {
        println("Mirror deleted.")
      }
    }
    "list" => {
      let list : @v1.MirrorList = decode_response(result)
      if !json {
        if list.items.is_empty() {
          println("No push mirrors.")
        }
        for item in list.items {
          print_mirror(item)
        }
      }
    }
    "history" => {
      let history : @v1.ListResponse[@v1.MirrorAttempt] = decode_response(
        result,
      )
      if !json {
        if history.items.is_empty() {
          println("No transfer attempts.")
        }
        for item in history.items {
          println(
            "\{terminal_text(item.started_at)}\t\{terminal_text(item.status)}\t\{terminal_text(item.error)}",
          )
        }
      }
    }
    _ => {
      let mirror : @v1.Mirror = decode_response(result)
      if action == "public-key" {
        let output = OutputPolicy::PublicKey(mirror).prepare()
        if json {
          println(output.stringify())
        } else {
          println(terminal_text(mirror.public_key))
        }
        return
      }
      if !json {
        print_mirror(mirror)
        if action == "view" {
          println(
            "  Force updates: \{mirror.force_push}    Prune: \{mirror.prune}",
          )
          if mirror.fingerprints.is_empty() {
            println("  Host unverified")
          }
          for fingerprint in mirror.fingerprints {
            println("  Trusted host: \{terminal_text(fingerprint)}")
          }
        }
      }
    }
  }
  if json {
    remove_credentials(result)
    println(result.stringify())
  }
}

///|
fn print_mirror(item : @v1.Mirror) -> Unit {
  let scope = match item.branch.0 {
    Some(name) => "branch " + terminal_text(name)
    None => "all branches and tags"
  }
  println(
    "\{item.id.0}\t\{terminal_text(item.url)}\t\{scope}\t\{terminal_text(item.status)}\tversion \{item.version.0}",
  )
  if !item.error.is_empty() {
    println("  \{terminal_text(item.error)}")
  }
}
