///|
fn webhook_command() -> @argparse.Command {
  let id = @argparse.PositionArg(
    "number",
    num_args=@argparse.ValueRange::single(),
    about="Webhook ID from webhook list --json.",
  )
  let body = @argparse.OptionArg(
    "body-file",
    required=true,
    about="Private JSON file with webhook settings.",
  )
  let delivery = @argparse.OptionArg(
    "delivery",
    required=true,
    about="Delivery ID from webhook deliveries --json.",
  )
  @argparse.Command(
    "webhook",
    about="Manage webhooks and deliveries with repository manager access.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List signed webhooks and their versions.
          #|Example: moonhub webhook list --json
        ),
        options=[repo_option()],
      ),
      @argparse.Command(
        "create",
        about=(
          #|Create a signed webhook. Omit version from the JSON file.
          #|Example: moonhub webhook create --body-file hook.json
        ),
        options=[repo_option(), body],
      ),
      @argparse.Command(
        "edit",
        about=(
          #|Update a webhook with its current version. Omit the secret to preserve it.
          #|Example: moonhub webhook edit 1 --body-file hook.json
        ),
        positionals=[id],
        options=[repo_option(), body],
      ),
      @argparse.Command(
        "deliveries",
        about=(
          #|List delivery IDs and states.
          #|Example: moonhub webhook deliveries 1 --page 2
        ),
        positionals=[id],
        options=[repo_option(), page_option()],
      ),
      @argparse.Command(
        "delivery",
        about=(
          #|Show request and response details for a delivery.
          #|Example: moonhub webhook delivery 1 --delivery 42
        ),
        positionals=[id],
        options=[repo_option(), delivery],
      ),
      @argparse.Command(
        "redeliver",
        about=(
          #|Retry a delivery to the webhook endpoint.
          #|Example: moonhub webhook redeliver 1 --delivery 42
        ),
        positionals=[id],
        options=[repo_option(), delivery],
      ),
      @argparse.Command(
        "ping",
        about=(
          #|Send a test event to the endpoint.
          #|Example: moonhub webhook ping 1
        ),
        positionals=[id],
        options=[repo_option()],
      ),
      @argparse.Command(
        "delete",
        about=(
          #|Delete a webhook at its observed version.
          #|Example: moonhub webhook delete 1 --version 2
        ),
        positionals=[id],
        options=[
          repo_option(),
          @argparse.OptionArg(
            "version",
            required=true,
            about="Current version from webhook list --json.",
          ),
        ],
      ),
    ],
  )
}

///|
async fn run_webhook(
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let id = option(options, "number").map(decimal).unwrap_or("")
  let (path, body) : (String, Json?) = match action {
    "list" => ("\{base}/hooks", None)
    "create" | "edit" => {
      let file = required(options, "body-file")
      let text = read_text_input(
        file,
        65536L,
        "webhook --body-file",
        ignore_bom=true,
      )
      let body = @json.parse(text) catch {
        (_ : @json.ParseError) => raise Invalid("invalid webhook JSON file")
      }
      let body = try {
        if action == "edit" {
          ToJson::to_json((@v1.decode_request(body) : @v1.EditWebhook))
        } else {
          ToJson::to_json((@v1.decode_request(body) : @v1.CreateWebhook))
        }
      } catch {
        _ => raise Invalid("invalid webhook JSON file")
      }
      (
        "\{base}/hooks" + (if action == "edit" { "/\{id}" } else { "" }),
        Some(body),
      )
    }
    "deliveries" =>
      ("\{base}/hooks/\{id}/deliveries?page=\{page_number(options)}", None)
    "delivery" =>
      (
        "\{base}/hooks/\{id}/deliveries/\{decimal(required(options,"delivery"))}",
        None,
      )
    "redeliver" =>
      (
        "\{base}/hooks/\{id}/deliveries/\{decimal(required(options,"delivery"))}/redeliver",
        Some(ToJson::to_json(@v1.EmptyRequest::{ })),
      )
    "ping" =>
      ("\{base}/hooks/\{id}/ping", Some(ToJson::to_json(@v1.EmptyRequest::{ })))
    "delete" =>
      (
        "\{base}/hooks/\{id}/delete",
        Some(
          ToJson::to_json(@v1.VersionRequest::{
            version: contract_option(options, "version"),
          }),
        ),
      )
    _ => raise Invalid("unsupported command")
  }
  let result = request(server, token, path, body, allow_http~)
  let json = options.flags.get("json").unwrap_or(false)
  match action {
    "list" => ignore((decode_response(result) : @v1.ListResponse[@v1.Hook]))
    "create" | "edit" => ignore((decode_response(result) : @v1.Hook))
    "deliveries" =>
      ignore((decode_response(result) : @v1.PageResponse[@v1.Delivery]))
    "delivery" => ignore((decode_response(result) : @v1.DeliveryDetail))
    _ => require_acknowledgement(result)
  }
  remove_credentials(result)
  if action is ("list" | "deliveries") {
    print_json_items(result, json)
  } else {
    println(result.stringify())
  }
}
