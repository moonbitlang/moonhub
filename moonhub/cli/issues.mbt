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
          #|Example: moonhub issue view 12 --page 2 --json
        ),
        positionals=[number],
        options=[repo_option(), page_option()],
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
  let assignment : @v1.Nullable[@v1.ResourceId]? = option(options, "assignee").map(id => {
      if id == "0" {
        Nullable(None)
      } else {
        Nullable(Some(contract_option(options, "assignee")))
      }
    },
  )
  let (path, body) : (String, Json?) = match action {
    "list" =>
      (
        "\{base}/issues?status=\{escape(required(options, "status"))}&page=\{page_number(options)}",
        None,
      )
    "view" => ("\{base}/issues/\{id}?page=\{page_number(options)}", None)
    "create" =>
      (
        "\{base}/issues",
        Some(
          ToJson::to_json(@v1.CreateIssue::{
            title: required(options, "title"),
            description: Some(read_body(options)),
            assignee: assignment,
          }),
        ),
      )
    "comment" =>
      (
        "\{base}/issues/\{id}/comment",
        Some(ToJson::to_json(@v1.IssueComment::{ body: read_body(options), })),
      )
    "close" | "reopen" =>
      (
        "\{base}/issues/\{id}/\{action}",
        Some(
          ToJson::to_json(@v1.ChangeStatus::{
            edit_version: contract_option(options, "edit-version"),
          }),
        ),
      )
    "edit" =>
      (
        "\{base}/issues/\{id}/edit",
        Some(
          ToJson::to_json(@v1.EditIssue::{
            edit_version: contract_option(options, "edit-version"),
            title: option(options, "title"),
            description: if option(options, "body-file") is Some(_) {
              Some(read_body(options))
            } else {
              None
            },
            assignee: assignment,
          }),
        ),
      )
    _ => raise Invalid("unsupported command")
  }
  let result = request(server, token, path, body, allow_http~)
  let items : Array[@v1.IssueResponse] = match action {
    "list" =>
      (decode_response(result) : @v1.PageResponse[@v1.IssueResponse]).items
    "view" => [(decode_response(result) : @v1.IssueDetail).issue]
    _ => [decode_response(result)]
  }
  if options.flags.get("json").unwrap_or(false) {
    println(result.stringify())
  } else {
    for issue in items {
      let status = match issue.status {
        Open => "open"
        Closed => "closed"
      }
      println("\{issue.number.0}\t\{status}\t\{terminal_text(issue.title)}")
    }
    if action == "view" {
      println(result.stringify())
    }
  }
}
