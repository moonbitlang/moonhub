///|
fn inbox_command() -> @argparse.Command {
  @argparse.Command(
    "inbox",
    about="Read notifications and review requests.",
    default_subcommand="list",
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List notifications.
          #|Example: moonhub inbox list --filter reviews
        ),
        options=[
          page_option(),
          @argparse.OptionArg(
            "filter",
            default_values=["unread"],
            about="Select unread, all, reviews or assigned.",
          ),
        ],
      ),
      @argparse.Command(
        "read",
        about=(
          #|Mark a notification as read.
          #|Example: moonhub inbox read 25
        ),
        positionals=[
          @argparse.PositionArg(
            "number",
            num_args=@argparse.ValueRange::single(),
            about="Notification ID from inbox --json.",
          ),
        ],
      ),
    ],
  )
}

///|
async fn run_inbox(
  action : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let id = option(options, "number").map(decimal).unwrap_or("")
  let (path, body) : (String, Json?) = match action {
    "list" =>
      (
        "/inbox?filter=\{escape(required(options, "filter"))}&page=\{page_number(options)}",
        None,
      )
    "read" =>
      ("/inbox/\{id}/read", Some(ToJson::to_json(@v1.EmptyRequest::{ })))
    _ => raise Invalid("unsupported command")
  }
  let result = request(server, token, path, body, allow_http~)
  let json = options.flags.get("json").unwrap_or(false)
  if action == "list" {
    let page : @v1.InboxPage = decode_response(result)
    if !json {
      for item in page.items {
        println("\{terminal_text(item.kind)}\t\{terminal_text(item.title)}")
      }
      return
    }
  } else {
    ignore((decode_response(result) : @v1.NotificationLink))
  }
  println(result.stringify())
}
