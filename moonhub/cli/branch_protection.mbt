///|
fn branch_protection_command() -> @argparse.Command {
  let branch = @argparse.PositionArg(
    "branch-name",
    num_args=@argparse.ValueRange::single(),
    about="Exact Git branch name.",
  )
  @argparse.Command(
    "branch-protection",
    about="Manage repository branch protection rules.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List rules and requirements.
          #|Example: moonhub branch-protection list
        ),
        options=[repo_option()],
      ),
      @argparse.Command(
        "set",
        about=(
          #|Create or replace a protection rule.
          #|Example: moonhub branch-protection set main --rules-file rules.json
        ),
        positionals=[branch],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "rules-file",
            required=true,
            about="JSON with required_approvals, allow_self_approval and required_checks.",
          ),
        ],
      ),
      @argparse.Command(
        "remove",
        about=(
          #|Remove a protection rule.
          #|Example: moonhub branch-protection remove main
        ),
        positionals=[branch],
        options=[repo_option()],
      ),
    ],
  )
}

///|
async fn run_branch_protection(
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let endpoint = base + "/branch-protection"
  let result = if action == "list" {
    request(server, token, endpoint, None, allow_http~)
  } else {
    guard option(options, "branch-name") is Some(branch) else {
      raise Invalid("branch name is required")
    }
    let path = endpoint + "?branch=" + escape(branch)
    if action == "set" {
      let source = read_text_input(
        required(options, "rules-file"),
        65536L,
        "--rules-file",
      )
      let body = @json.parse(source) catch {
        _ => raise Invalid("--rules-file must contain valid JSON")
      }
      guard body is Object(_) else {
        raise Invalid("--rules-file must contain a JSON object")
      }
      request(server, token, path, Some(body), allow_http~)
    } else {
      guard exchange_api(
          server,
          token,
          Delete,
          path,
          None,
          "application/json",
          allow_http,
        )
        is Some(result) else {
        raise InvalidResponse
      }
      result
    }
  }
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else if action == "list" {
    guard result is { "items": Array(items), .. } else { raise InvalidResponse }
    for item in items {
      guard item
        is {
          "branch": String(branch),
          "required_approvals": String(approvals),
          "allow_self_approval": True
          | False as self_approval,
          "required_checks": Array(checks),
          ..
        } else {
        raise InvalidResponse
      }
      println(
        "\{terminal_text(branch)}\tapprovals: \{terminal_text(approvals)}\tallow self-approval: \{self_approval is True}",
      )
      for check in checks {
        guard check is String(selector) else { raise InvalidResponse }
        println("  \{terminal_text(selector)}")
      }
    }
  } else {
    guard result
      is { "branch": String(branch), "protected": True | False as enabled, .. } else {
      raise InvalidResponse
    }
    let status = if enabled is True {
      "Protected"
    } else {
      "Removed protection from"
    }
    println("\{status} \{terminal_text(branch)}.")
  }
}
