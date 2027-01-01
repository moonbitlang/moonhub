///|
fn org_command() -> @argparse.Command {
  let org_arg = @argparse.PositionArg(
    "org",
    num_args=@argparse.ValueRange::single(),
    about="Organization handle.",
  )
  let user_arg = @argparse.PositionArg(
    "username",
    num_args=@argparse.ValueRange::single(),
    about="Account username.",
  )
  let id_arg = @argparse.PositionArg(
    "id",
    num_args=@argparse.ValueRange::single(),
    about="Numeric resource ID.",
  )
  let secret_arg = @argparse.PositionArg(
    "name",
    num_args=@argparse.ValueRange::single(),
    about="Organization secret name.",
  )
  let display_name = @argparse.OptionArg(
    "display-name",
    required=true,
    about="Organization display name (1-100 characters).",
  )
  let version_opt = @argparse.OptionArg(
    "version",
    required=true,
    about="Observed resource version from list --json.",
  )
  let body_file = @argparse.OptionArg(
    "body-file",
    required=true,
    about="Private UTF-8 input file.",
  )
  @argparse.Command(
    "org",
    about="Manage organizations, members, invitations, org secrets, and org webhooks.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List organizations you belong to.
          #|Example: moonhub org list --json
        ),
      ),
      @argparse.Command(
        "view",
        about=(
          #|Show organization metadata, counts, and your role.
          #|Example: moonhub org view acme
        ),
        positionals=[org_arg],
      ),
      @argparse.Command(
        "create",
        about=(
          #|Create a new organization.
          #|Example: moonhub org create acme --display-name "Acme Corp"
        ),
        positionals=[org_arg],
        options=[display_name],
      ),
      @argparse.Command(
        "rename",
        about=(
          #|Update an organization's display name.
          #|Example: moonhub org rename acme --display-name "Acme Labs"
        ),
        positionals=[org_arg],
        options=[display_name],
      ),
      @argparse.Command(
        "delete",
        about=(
          #|Delete an empty organization (requires owner access and exact --confirm).
          #|Example: moonhub org delete acme --confirm acme
        ),
        positionals=[org_arg],
        options=[
          @argparse.OptionArg(
            "confirm",
            required=true,
            about="Exact organization handle to confirm deletion.",
          ),
        ],
      ),
      @argparse.Command(
        "repos",
        about=(
          #|List repositories in an organization.
          #|Example: moonhub org repos acme --page 1
        ),
        positionals=[org_arg],
        options=[page_option()],
      ),
      @argparse.Command(
        "members",
        about=(
          #|List members of an organization.
          #|Example: moonhub org members acme
        ),
        positionals=[org_arg],
      ),
      @argparse.Command(
        "member-role",
        about=(
          #|Change an organization member's role (owner, admin, or member).
          #|Example: moonhub org member-role acme bob --role admin
        ),
        positionals=[org_arg, user_arg],
        options=[
          @argparse.OptionArg(
            "role",
            required=true,
            about="Target role: owner, admin, or member.",
          ),
        ],
      ),
      @argparse.Command(
        "member-remove",
        about=(
          #|Remove a member from an organization.
          #|Example: moonhub org member-remove acme bob
        ),
        positionals=[org_arg, user_arg],
      ),
      @argparse.Command(
        "invitations",
        about=(
          #|List organization invitations (requires org owner or admin).
          #|Example: moonhub org invitations acme
        ),
        positionals=[org_arg],
      ),
      @argparse.Command(
        "invite",
        about=(
          #|Invite an existing user by username or email to an organization.
          #|Example: moonhub org invite acme bob --role member
        ),
        positionals=[
          org_arg,
          @argparse.PositionArg(
            "recipient",
            num_args=@argparse.ValueRange::single(),
            about="Existing user's username or email address.",
          ),
        ],
        options=[
          @argparse.OptionArg(
            "role",
            default_values=["member"],
            about="Invitation role: member or admin.",
          ),
        ],
      ),
      @argparse.Command(
        "revoke-invitation",
        about=(
          #|Revoke a pending organization invitation.
          #|Example: moonhub org revoke-invitation acme 12
        ),
        positionals=[org_arg, id_arg],
      ),
      @argparse.Command(
        "secret-list",
        about=(
          #|List organization shared CI secrets and their versions.
          #|Example: moonhub org secret-list acme --json
        ),
        positionals=[org_arg],
      ),
      @argparse.Command(
        "secret-set",
        about=(
          #|Create or rotate an organization shared CI secret from a private file.
          #|Example: moonhub org secret-set acme DEPLOY_TOKEN --body-file secret.txt
        ),
        positionals=[org_arg, secret_arg],
        options=[
          body_file,
          @argparse.OptionArg(
            "version",
            about="Observed version when rotating an existing secret (omit or 0 to create).",
          ),
        ],
      ),
      @argparse.Command(
        "secret-delete",
        about=(
          #|Delete an organization shared CI secret at its observed version.
          #|Example: moonhub org secret-delete acme DEPLOY_TOKEN --version 2
        ),
        positionals=[org_arg, secret_arg],
        options=[version_opt],
      ),
      @argparse.Command(
        "webhook-list",
        about=(
          #|List organization webhooks and their versions.
          #|Example: moonhub org webhook-list acme --json
        ),
        positionals=[org_arg],
      ),
      @argparse.Command(
        "webhook-create",
        about=(
          #|Create a signed organization webhook from a JSON file.
          #|Example: moonhub org webhook-create acme --body-file hook.json
        ),
        positionals=[org_arg],
        options=[body_file],
      ),
      @argparse.Command(
        "webhook-edit",
        about=(
          #|Update an organization webhook at its observed version. Omit secret to keep it.
          #|Example: moonhub org webhook-edit acme 1 --body-file hook.json
        ),
        positionals=[org_arg, id_arg],
        options=[body_file],
      ),
      @argparse.Command(
        "webhook-ping",
        about=(
          #|Queue a signed test ping event for an organization webhook.
          #|Example: moonhub org webhook-ping acme 1
        ),
        positionals=[org_arg, id_arg],
      ),
      @argparse.Command(
        "webhook-deliveries",
        about=(
          #|List recent deliveries for an organization webhook.
          #|Example: moonhub org webhook-deliveries acme 1
        ),
        positionals=[org_arg, id_arg],
      ),
      @argparse.Command(
        "webhook-redeliver",
        about=(
          #|Retry a completed or failed organization webhook delivery.
          #|Example: moonhub org webhook-redeliver acme 1 --delivery 42
        ),
        positionals=[org_arg, id_arg],
        options=[
          @argparse.OptionArg(
            "delivery",
            required=true,
            about="Delivery ID from org webhook-deliveries --json.",
          ),
        ],
      ),
      @argparse.Command(
        "webhook-delete",
        about=(
          #|Delete an organization webhook at its observed version.
          #|Example: moonhub org webhook-delete acme 1 --version 2
        ),
        positionals=[org_arg, id_arg],
        options=[version_opt],
      ),
    ],
  )
}

///|
fn valid_org_arg(options : @argparse.Matches) -> String raise CliError {
  let org = required(options, "org")
  guard @domain.valid_repo_owner(org) else {
    raise Invalid("org must be an exact organization handle")
  }
  org
}

///|
async fn run_org(
  action : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "list" => {
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs",
        None,
        allow_http~,
      )
      let list : @v1.ListResponse[@v1.OrgSummary] = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        for item in list.items {
          let role = item.role.unwrap_or("site admin")
          println(
            terminal_text(
              "\{item.name_key}\t\{item.display_name}\t\{role}\t\{item.member_count.0} members\t\{item.repository_count.0} repos",
            ),
          )
        }
      }
    }
    "view" => {
      let org = valid_org_arg(options)
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs/\{escape(org)}",
        None,
        allow_http~,
      )
      let item : @v1.OrgSummary = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        println(
          terminal_text(
            "\{item.name_key} (\{item.display_name}) role=\{item.role.unwrap_or("site admin")} members=\{item.member_count.0} repos=\{item.repository_count.0}",
          ),
        )
      }
    }
    "create" => {
      let org = valid_org_arg(options)
      let input : @v1.CreateOrg = {
        name_key: org,
        display_name: required(options, "display-name"),
      }
      let result = request_with_method(
        server,
        token,
        @http.Post,
        "/orgs",
        Some(ToJson::to_json(input)),
        allow_http~,
      )
      let item : @v1.OrgSummary = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        println(
          terminal_text(
            "Created organization \{item.name_key} (\{item.display_name})",
          ),
        )
      }
    }
    "rename" => {
      let org = valid_org_arg(options)
      let input : @v1.UpdateOrg = {
        display_name: required(options, "display-name"),
      }
      let result = request_with_method(
        server,
        token,
        @http.Patch,
        "/orgs/\{escape(org)}",
        Some(ToJson::to_json(input)),
        allow_http~,
      )
      let item : @v1.OrgSummary = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        println(
          terminal_text("Renamed \{item.name_key} to \{item.display_name}"),
        )
      }
    }
    "delete" => {
      let org = valid_org_arg(options)
      let confirm = required(options, "confirm")
      let result = request_with_method(
        server,
        token,
        @http.Delete,
        "/orgs/\{escape(org)}?confirm=\{escape(confirm)}",
        None,
        allow_http~,
      )
      require_acknowledgement(result)
      if json {
        println(result.stringify())
      } else {
        println(terminal_text("Deleted organization \{org}"))
      }
    }
    "repos" => {
      let org = valid_org_arg(options)
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs/\{escape(org)}/repos?page=\{page_number(options)}",
        None,
        allow_http~,
      )
      let page : @v1.PageResponse[String] = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        for name in page.items {
          println(terminal_text(name))
        }
        if page.has_more {
          println("More results available. Use --page to continue.")
        }
      }
    }
    "members" => {
      let org = valid_org_arg(options)
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs/\{escape(org)}/members",
        None,
        allow_http~,
      )
      let list : @v1.ListResponse[@v1.OrgMember] = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        for person in list.items {
          println(
            terminal_text(
              "\{person.name_key}\t\{person.display_name}\t\{person.role}",
            ),
          )
        }
      }
    }
    "member-role" => {
      let org = valid_org_arg(options)
      let username = required(options, "username")
      let input : @v1.UpdateOrgMemberRole = { role: required(options, "role"), }
      let result = request_with_method(
        server,
        token,
        @http.Patch,
        "/orgs/\{escape(org)}/members/\{escape(username)}",
        Some(ToJson::to_json(input)),
        allow_http~,
      )
      let person : @v1.OrgMember = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        println(
          terminal_text("Updated \{person.name_key} role to \{person.role}"),
        )
      }
    }
    "member-remove" => {
      let org = valid_org_arg(options)
      let username = required(options, "username")
      let result = request_with_method(
        server,
        token,
        @http.Delete,
        "/orgs/\{escape(org)}/members/\{escape(username)}",
        None,
        allow_http~,
      )
      require_acknowledgement(result)
      if json {
        println(result.stringify())
      } else {
        println(terminal_text("Removed \{username} from \{org}"))
      }
    }
    "invitations" => {
      let org = valid_org_arg(options)
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs/\{escape(org)}/invitations",
        None,
        allow_http~,
      )
      let list : @v1.ListResponse[@v1.OrgInvitation] = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        for inv in list.items {
          println(
            terminal_text(
              "\{inv.id.0}\t\{inv.name_key}\t\{inv.role.unwrap_or("")}\t\{inv.status}",
            ),
          )
        }
      }
    }
    "invite" => {
      let org = valid_org_arg(options)
      let input : @v1.CreateOrgInvitation = {
        recipient: required(options, "recipient"),
        role: option(options, "role"),
      }
      let result = request_with_method(
        server,
        token,
        @http.Post,
        "/orgs/\{escape(org)}/invitations",
        Some(ToJson::to_json(input)),
        allow_http~,
      )
      let inv : @v1.OrgInvitation = decode_response(result)
      if json {
        println(result.stringify())
      } else {
        println(
          terminal_text("Invited \{inv.name_key} (invitation #\{inv.id.0})"),
        )
      }
    }
    "revoke-invitation" => {
      let org = valid_org_arg(options)
      let id = decimal(required(options, "id"))
      let result = request_with_method(
        server,
        token,
        @http.Delete,
        "/orgs/\{escape(org)}/invitations/\{id}",
        None,
        allow_http~,
      )
      require_acknowledgement(result)
      if json {
        println(result.stringify())
      } else {
        println(terminal_text("Revoked invitation #\{id}"))
      }
    }
    "secret-list" => {
      let org = valid_org_arg(options)
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs/\{escape(org)}/secrets",
        None,
        allow_http~,
      )
      let list : @v1.ListResponse[@v1.OrgSecretMetadata] = decode_response(
        result,
      )
      let safe = ToJson::to_json(list)
      print_json_items(safe, json)
    }
    "secret-set" => {
      let org = valid_org_arg(options)
      let name = required(options, "name")
      let value = read_text_input(
        required(options, "body-file"),
        16384L,
        "org secret --body-file",
      )
      guard !value.is_empty() && !value.contains("\u{0000}") else {
        raise Invalid("secret value must be 1 to 16384 UTF-8 bytes without NUL")
      }
      let version : @v1.WriteVersion? = if option(options, "version") is Some(_) {
        Some(contract_option(options, "version"))
      } else {
        None
      }
      let input : @v1.SaveOrgSecret = { value, version, }
      let result = request_with_method(
        server,
        token,
        @http.Put,
        "/orgs/\{escape(org)}/secrets/\{escape(name)}",
        Some(ToJson::to_json(input)),
        allow_http~,
      )
      let meta : @v1.OrgSecretMetadata = decode_response(result)
      println(ToJson::to_json(meta).stringify())
    }
    "secret-delete" => {
      let org = valid_org_arg(options)
      let name = required(options, "name")
      let version = decimal(required(options, "version"))
      let result = request_with_method(
        server,
        token,
        @http.Delete,
        "/orgs/\{escape(org)}/secrets/\{escape(name)}?version=\{version}",
        None,
        allow_http~,
      )
      require_acknowledgement(result)
      println(ToJson::to_json(@v1.Acknowledgement::{ ok: true, }).stringify())
    }
    "webhook-list" => {
      let org = valid_org_arg(options)
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs/\{escape(org)}/webhooks",
        None,
        allow_http~,
      )
      ignore((decode_response(result) : @v1.ListResponse[@v1.OrgWebhook]))
      remove_credentials(result)
      print_json_items(result, json)
    }
    "webhook-create" | "webhook-edit" => {
      let org = valid_org_arg(options)
      let text = read_text_input(
        required(options, "body-file"),
        65536L,
        "org webhook --body-file",
        ignore_bom=true,
      )
      let parsed = @json.parse(text) catch {
        (_ : @json.ParseError) => raise Invalid("invalid webhook JSON file")
      }
      let (verb, path, payload) = if action == "webhook-edit" {
        let id = decimal(required(options, "id"))
        let decoded : @v1.UpdateOrgWebhook = @v1.decode_request(parsed) catch {
          _ => raise Invalid("invalid webhook JSON file")
        }
        (
          @http.Patch,
          "/orgs/\{escape(org)}/webhooks/\{id}",
          ToJson::to_json(decoded),
        )
      } else {
        let decoded : @v1.CreateOrgWebhook = @v1.decode_request(parsed) catch {
          _ => raise Invalid("invalid webhook JSON file")
        }
        (@http.Post, "/orgs/\{escape(org)}/webhooks", ToJson::to_json(decoded))
      }
      let result = request_with_method(
        server,
        token,
        verb,
        path,
        Some(payload),
        allow_http~,
      )
      ignore((decode_response(result) : @v1.OrgWebhook))
      remove_credentials(result)
      println(result.stringify())
    }
    "webhook-ping" => {
      let org = valid_org_arg(options)
      let id = decimal(required(options, "id"))
      let result = request_with_method(
        server,
        token,
        @http.Post,
        "/orgs/\{escape(org)}/webhooks/\{id}/ping",
        Some(ToJson::to_json(@v1.EmptyRequest::{ })),
        allow_http~,
      )
      require_acknowledgement(result)
      println(result.stringify())
    }
    "webhook-deliveries" => {
      let org = valid_org_arg(options)
      let id = decimal(required(options, "id"))
      let result = request_with_method(
        server,
        token,
        @http.Get,
        "/orgs/\{escape(org)}/webhooks/\{id}/deliveries",
        None,
        allow_http~,
      )
      ignore(
        (decode_response(result) : @v1.ListResponse[@v1.OrgWebhookDelivery]),
      )
      remove_credentials(result)
      print_json_items(result, json)
    }
    "webhook-redeliver" => {
      let org = valid_org_arg(options)
      let id = decimal(required(options, "id"))
      let delivery = decimal(required(options, "delivery"))
      let result = request_with_method(
        server,
        token,
        @http.Post,
        "/orgs/\{escape(org)}/webhooks/\{id}/deliveries/\{delivery}/redeliver",
        Some(ToJson::to_json(@v1.EmptyRequest::{ })),
        allow_http~,
      )
      require_acknowledgement(result)
      println(result.stringify())
    }
    "webhook-delete" => {
      let org = valid_org_arg(options)
      let id = decimal(required(options, "id"))
      let version = decimal(required(options, "version"))
      let result = request_with_method(
        server,
        token,
        @http.Delete,
        "/orgs/\{escape(org)}/webhooks/\{id}?version=\{version}",
        None,
        allow_http~,
      )
      require_acknowledgement(result)
      println(result.stringify())
    }
    _ => raise Invalid("unsupported command")
  }
}
