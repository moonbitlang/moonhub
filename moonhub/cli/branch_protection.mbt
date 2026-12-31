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
            about="JSON with required_approvals, allow_self_approval, required_checks and optional dismiss_stale_approvals, require_last_push_approval and check_policy (candidate, strict, loose).",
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
        ignore_bom=true,
      )
      let body = @json.parse(source) catch {
        _ => raise Invalid("--rules-file must contain valid JSON")
      }
      guard body is Object(_) else {
        raise Invalid("--rules-file must contain a JSON object")
      }
      let rules : @v1.SetBranchProtection = @v1.decode_request(body) catch {
        _ => raise Invalid("--rules-file must contain a branch protection rule")
      }
      request(server, token, path, Some(ToJson::to_json(rules)), allow_http~)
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
  let json = options.flags.get("json").unwrap_or(false)
  if action == "list" {
    let list : @v1.ListResponse[@v1.BranchProtection] = decode_response(result)
    if json {
      println(result.stringify())
      return
    }
    for item in list.items {
      println(
        "\{terminal_text(item.branch)}\tapprovals: \{item.required_approvals.0}\tallow self-approval: \{item.allow_self_approval}\tdismiss stale approvals: \{item.dismiss_stale_approvals}\trequire latest push approval: \{item.require_last_push_approval}\tcheck policy: \{terminal_text(item.check_policy)}",
      )
      for check in item.required_checks {
        let selector = check.selector()
        println("  \{terminal_text(selector)}")
      }
    }
  } else {
    let protection : @v1.ProtectionResult = decode_response(result)
    if json {
      println(result.stringify())
      return
    }
    let status = if protection.enabled {
      "Protected"
    } else {
      "Removed protection from"
    }
    println("\{status} \{terminal_text(protection.branch)}.")
  }
}
