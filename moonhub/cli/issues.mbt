///|
fn issue_command() -> @argparse.Command {
  let number = @argparse.PositionArg(
    "number",
    num_args=@argparse.ValueRange::single(),
    about="Issue number.",
  )
  let assignee = @argparse.OptionArg(
    "assignee",
    about="Account ID. Use 0 to remove the assignee.",
  )
  @argparse.Command(
    "issue",
    about="List, create, edit and discuss repository issues.",
    arg_required_else_help=true,
    subcommand_required=true,
    subcommands=[
      @argparse.Command(
        "list",
        about=(
          #|List issues.
          #|Example: moonhub issue list --status open
        ),
        options=[
          repo_option(),
          page_option(),
          @argparse.OptionArg(
            "status",
            default_values=["open"],
            about="Select open or closed.",
          ),
        ],
      ),
      @argparse.Command(
        "create",
        about=(
          #|Create an issue.
          #|Example: moonhub issue create --title "Fix bug"
        ),
        options=[
          repo_option(),
          @argparse.OptionArg("title", required=true, about="Issue title."),
          body_file_option(),
          assignee,
        ],
      ),
      @argparse.Command(
        "view",
        about=(
          #|Show the issue, comments and edit_version.
          #|Example: moonhub issue view 12 --json
        ),
        positionals=[number],
        options=[repo_option()],
      ),
      @argparse.Command(
        "comment",
        about=(
          #|Add a comment to an issue.
          #|Example: moonhub issue comment 12 --body-file comment.md
        ),
        positionals=[number],
        options=[repo_option(), body_file_option(required=true)],
      ),
      @argparse.Command(
        "close",
        about=(
          #|Close an issue.
          #|Example: moonhub issue close 12 --edit-version 2
        ),
        positionals=[number],
        options=[repo_option(), edit_version_option()],
      ),
      @argparse.Command(
        "reopen",
        about=(
          #|Reopen an issue.
          #|Example: moonhub issue reopen 12 --edit-version 2
        ),
        positionals=[number],
        options=[repo_option(), edit_version_option()],
      ),
      @argparse.Command(
        "edit",
        about=(
          #|Edit the issue, preserving omitted fields.
          #|Example: moonhub issue edit 12 --edit-version 2 --title "Updated title"
        ),
        positionals=[number],
        options=[
          repo_option(),
          edit_version_option(),
          @argparse.OptionArg("title", about="New title."),
          body_file_option(),
          assignee,
        ],
        groups=[
          @argparse.ArgGroup("changes", required=true, args=[
            "title", "body-file", "assignee",
          ]),
        ],
      ),
    ],
  )
}

///|
async fn run_issue(
  action : String,
  base : String,
  options : @argparse.Matches,
  server : String,
  token : String,
  allow_http~ : Bool,
) -> Unit {
  let id = option(options, "number").map(decimal).unwrap_or("")
  let (path, body) : (String, Json?) = match action {
    "list" =>
      (
        "\{base}/issues?status=\{escape(required(options, "status"))}&page=\{decimal(required(options, "page"))}",
        None,
      )
    "view" => ("\{base}/issues/\{id}", None)
    "create" =>
      (
        "\{base}/issues",
        Some({
          "title": required(options, "title"),
          "description": read_body(options),
          "assignee": option(options, "assignee").unwrap_or("0"),
        }),
      )
    "comment" =>
      ("\{base}/issues/\{id}/comment", Some({ "body": read_body(options) }))
    "close" | "reopen" =>
      (
        "\{base}/issues/\{id}/\{action}",
        Some({ "edit_version": decimal(required(options, "edit-version")) }),
      )
    "edit" => {
      let fields : Map[String, Json] = {
        "edit_version": Json(decimal(required(options, "edit-version"))),
      }
      if option(options, "title") is Some(title) {
        fields.set("title", Json(title))
      }
      if option(options, "body-file") is Some(_) {
        fields.set("description", Json(read_body(options)))
      }
      if option(options, "assignee") is Some(assignee) {
        fields.set("assignee", Json(assignee))
      }
      ("\{base}/issues/\{id}/edit", Some(Json(fields)))
    }
    _ => raise Invalid("unsupported command")
  }
  request_and_render(
    server,
    token,
    path,
    body,
    allow_http~,
    json=options.flags.get("json").unwrap_or(false),
  )
}
