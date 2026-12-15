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
fn mirror_settings(
  action : String,
  options : @argparse.Matches,
) -> Map[String, Json] raise CliError {
  let fields : Map[String, Json] = Map([])
  if action == "create" || options.sources.get("url") is Some(Argv) {
    fields["url"] = Json(required(options, "url"))
  }
  if options.sources.get("branch") is Some(Argv) {
    fields["branch"] = Json(required(options, "branch"))
  } else if options.flags.get("all-branches").unwrap_or(false) {
    fields["branch"] = Json::null()
  }
  for (name, field) in [("force-push", "force_push"), ("prune", "prune")] {
    if options.sources.get(name) is Some(Argv) {
      fields[field] = match required(options, name) {
        "true" => Json(true)
        "false" => Json(false)
        _ => raise Invalid("--\{name} must be true or false")
      }
    }
  }
  fields
}

///|
// Confirmation trusts the entire scan. Never accept a matching key alongside
// an unrecognized one, or advance to a newer version during verification.
fn mirror_confirmation(
  scan : Json,
  version : String,
  expected : String,
) -> Json raise CliError {
  guard scan
    is {
      "version": String(observed),
      "host_check": {
        "challenge": String(challenge),
        "fingerprints": Array(keys),
        ..
      },
      ..
    } &&
    observed == version &&
    !challenge.is_empty() else {
    raise InvalidResponse
  }
  guard keys is [String(fingerprint)] && fingerprint == expected else {
    raise Invalid("SSH host fingerprint mismatch. Host trust was not changed.")
  }
  { "version": version, "challenge": challenge }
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
        Some(Json(mirror_settings(action, options))),
        allow_http~,
      )
    _ => {
      let fields = if action == "edit" {
        mirror_settings(action, options)
      } else {
        Map([])
      }
      let version = if options.sources.get("version") is Some(Argv) {
        decimal(required(options, "version"))
      } else {
        guard request(server, token, path, None, allow_http~)
          is { "version": String(version), .. } else {
          raise InvalidResponse
        }
        decimal(version) catch {
          _ => raise InvalidResponse
        }
      }
      fields["version"] = Json(version)
      match action {
        "verify-host" => {
          let expected = required(options, "fingerprint")
          let scan = request(
            server,
            token,
            path + "/initialize-host",
            Some(Json(fields)),
            allow_http~,
          )
          let confirmation = mirror_confirmation(scan, version, expected)
          request(
            server,
            token,
            path + "/confirm-host",
            Some(confirmation),
            allow_http~,
          )
        }
        "sync" | "delete" =>
          request(
            server,
            token,
            path + "/" + action,
            Some(Json(fields)),
            allow_http~,
          )
        "edit" | "enable" | "disable" => {
          if action != "edit" {
            fields["active"] = Json(action == "enable")
          }
          request(server, token, path, Some(Json(fields)), allow_http~)
        }
        _ => raise Invalid("unknown mirror command")
      }
    }
  }
  let json = options.flags.get("json").unwrap_or(false)
  if action == "public-key" {
    guard result is { "public_key": String(key), .. } && !key.is_empty() else {
      raise Invalid(
        "This mirror has no SSH key. Save its settings to generate one.",
      )
    }
    if json {
      println(({ "public_key": key } : Json).stringify())
    } else {
      println(terminal_text(key))
    }
  } else if json {
    println(result.stringify())
  } else {
    match (action, result) {
      ("delete", { "ok": True, .. }) => println("Mirror deleted.")
      ("list", { "items": Array(items), .. }) => {
        if items.is_empty() {
          println("No push mirrors.")
        }
        for item in items {
          print_mirror(item)
        }
      }
      ("history", { "items": Array(items), .. }) => {
        if items.is_empty() {
          println("No transfer attempts.")
        }
        for item in items {
          guard item
            is {
              "started_at": String(start),
              "status": String(status),
              "error": String(error),
              ..
            } else {
            raise InvalidResponse
          }
          println(
            "\{terminal_text(start)}\t\{terminal_text(status)}\t\{terminal_text(error)}",
          )
        }
      }
      (
        "view",
        {
          "force_push": force,
          "prune": prune,
          "fingerprints": Array(trusted),
          ..
        },
      ) => {
        print_mirror(result)
        println("  Force updates: \{force is True}    Prune: \{prune is True}")
        if trusted.is_empty() {
          println("  Host unverified")
        }
        for key in trusted {
          guard key is String(fingerprint) else { raise InvalidResponse }
          println("  Trusted host: \{terminal_text(fingerprint)}")
        }
      }
      _ => print_mirror(result)
    }
  }
}

///|
fn print_mirror(item : Json) -> Unit raise CliError {
  guard item
    is {
      "id": String(id),
      "version": String(version),
      "url": String(url),
      "branch": branch,
      "status": String(status),
      "error": String(error),
      ..
    } else {
    raise InvalidResponse
  }
  let scope = match branch {
    String(name) => "branch " + terminal_text(name)
    Null => "all branches and tags"
    _ => raise InvalidResponse
  }
  println(
    "\{terminal_text(id)}\t\{terminal_text(url)}\t\{scope}\t\{terminal_text(status)}\tversion \{terminal_text(version)}",
  )
  if !error.is_empty() {
    println("  \{terminal_text(error)}")
  }
}
