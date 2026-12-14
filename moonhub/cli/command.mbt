///|
pub const CLI_VERSION : String = "0.1.3"

///|
fn command_groups() -> Array[(String, Array[String])] {
  [
    ("auth", ["setup", "login", "status", "logout", "token"]),
    ("api", []),
    ("repo", ["list", "create", "view", "branches", "tree", "file", "log"]),
    ("release", ["create", "upload", "publish"]),
    ("ssh-key", ["add", "list", "delete"]),
    ("branch-protection", ["list", "set", "remove"]),
    (
      "mirror",
      [
        "list", "create", "view", "edit", "public-key", "verify-host", "enable",
        "disable", "sync", "status", "history", "delete",
      ],
    ),
    (
      "mr",
      [
        "list", "create", "view", "diff", "checks", "comment", "review", "request-review",
        "merge", "queue", "jump-queue", "dequeue", "approve-checks", "close", "reopen",
        "draft", "ready", "edit", "checkout", "delete-comment", "restore-comment",
        "discussions", "inline-comment", "reply", "resolve-discussion", "reopen-discussion",
      ],
    ),
    ("issue", ["list", "create", "view", "comment", "close", "reopen", "edit"]),
    ("ci", ["list", "run", "view", "watch", "logs", "rerun", "cancel"]),
    ("inbox", ["list", "read"]),
    ("attachment", ["upload"]),
    (
      "webhook",
      [
        "list", "create", "edit", "deliveries", "delivery", "redeliver", "ping",
        "delete",
      ],
    ),
    ("secret", ["list", "set", "delete"]),
    ("variable", ["list", "set", "delete"]),
  ]
}

///|
fn command_option_names() -> Array[String] {
  [
    "server", "token-file", "repo", "page", "status", "filter", "title", "body-file",
    "file", "delivery", "source", "target", "version", "edit-version", "decision",
    "reviewer", "comment", "format", "file-id", "mode", "ignore-comments", "ignore-tests",
    "context-lines", "document-id", "hunk-id", "diff-page", "commit", "path", "side",
    "start-line", "end-line", "discussion", "state-version", "assignee", "workflow",
    "inputs-file", "jobs", "runner-group", "branch", "attempt", "after", "visibility",
    "key-file", "queue-entry",
  ]
}

///|
// Keep legacy global argument placement while exposing relevant options in
// each command's help. Child definitions override visibility, not semantics.
fn client_option(
  name : String,
  hidden~ : Bool = false,
  group~ : String = "",
  action~ : String = "",
) -> @argparse.OptionArg {
  let env : StringView? = match name {
    "server" => Some("MOONHUB_SERVER")
    "repo" => Some("MOONHUB_REPOSITORY")
    _ => None
  }
  let defaults : Array[String]? = match name {
    "page" => Some(["1"])
    "status" => Some(["open"])
    "filter" => Some([if group == "mr" { "all" } else { "unread" }])
    "after" => Some(["0"])
    "visibility" => Some(["private"])
    _ => None
  }
  let default_values = defaults.map(values => values[:])
  @argparse.OptionArg(
    name,
    about=if group == "mr" && action == "queue" && name == "branch" {
      "Exact target branch whose merge queue to list."
    } else {
      option_description(name, group~)
    },
    env?,
    default_values?,
    global=!(name
      is ("timeout"
      | "ref"
      | "rules-file"
      | "url"
      | "fingerprint"
      | "force-push"
      | "prune"
      | "namespace"
      | "body"
      | "name"
      | "label")),
    hidden~,
    required=required_action_options(group, action).contains(name),
  )
}

///|
fn action_options(group : String, action : String) -> Array[String] {
  match (group, action) {
    ("mirror", "create") => ["url", "branch", "force-push", "prune"]
    ("mirror", "edit") => ["url", "branch", "force-push", "prune", "version"]
    ("mirror", "verify-host") => ["fingerprint", "version"]
    ("mirror", "enable" | "disable" | "sync" | "delete") => ["version"]
    ("branch-protection", "set") => ["rules-file"]
    ("mr" | "issue", "list") => ["status", "page"]
    ("repo", "list") => ["namespace", "page"]
    ("repo", "create") => ["visibility"]
    ("release", "create") => ["title", "target", "body-file"]
    ("release", "upload") => ["file", "name", "label"]
    ("repo", "branches") => ["page"]
    ("repo", "tree") => ["ref", "path", "page"]
    ("repo", "file") => ["ref"]
    ("repo", "log") => ["ref", "page"]
    ("ssh-key", "add") => ["title", "key-file"]
    ("mr", "create") => ["title", "source", "target", "body", "body-file"]
    ("mr", "checkout") => ["branch"]
    ("mr", "diff") =>
      [
        "version", "commit", "format", "file-id", "page", "mode", "ignore-comments",
        "ignore-tests", "context-lines",
      ]
    ("mr", "comment") => ["version", "body-file"]
    ("mr", "review") => ["version", "decision", "body-file"]
    ("mr", "request-review") => ["version", "reviewer"]
    ("mr", "merge" | "jump-queue") => ["version", "edit-version"]
    ("mr", "queue") => ["branch"]
    ("mr", "dequeue") => ["queue-entry"]
    ("mr", "approve-checks") => ["version"]
    ("mr" | "issue", "close" | "reopen") | ("mr", "draft" | "ready") =>
      ["edit-version"]
    ("mr", "edit") => ["edit-version", "title", "body-file", "target"]
    ("mr", "delete-comment" | "restore-comment") => ["comment", "version"]
    ("mr", "discussions") => ["discussion", "filter", "page"]
    ("mr", "inline-comment") =>
      [
        "version", "commit", "path", "side", "start-line", "end-line", "body-file",
        "document-id", "file-id", "hunk-id", "diff-page", "mode", "ignore-comments",
        "ignore-tests", "context-lines",
      ]
    ("mr", "reply") => ["discussion", "body-file"]
    ("mr", "resolve-discussion" | "reopen-discussion") =>
      ["discussion", "state-version"]
    ("issue", "create") => ["title", "body-file", "assignee"]
    ("issue", "comment") => ["body-file"]
    ("issue", "edit") => ["edit-version", "title", "body-file", "assignee"]
    ("ci", "run") =>
      ["branch", "workflow", "jobs", "runner-group", "inputs-file"]
    ("ci", "logs") => ["attempt", "after"]
    ("ci", "watch") | ("mr", "checks") => ["timeout"]
    ("inbox", "list") => ["filter", "page"]
    ("attachment", "upload") => ["file"]
    ("webhook", "create" | "edit") => ["body-file"]
    ("webhook", "deliveries") => ["page"]
    ("webhook", "delivery" | "redeliver") => ["delivery"]
    ("webhook" | "secret" | "variable", "delete") => ["version"]
    ("secret", "set") => ["version", "branch", "workflow", "body-file"]
    ("variable", "set") => ["version", "body-file"]
    _ => []
  }
}

///|
fn required_action_options(group : String, action : String) -> Array[String] {
  match (group, action) {
    ("branch-protection", "set") => ["rules-file"]
    ("ssh-key", "add") => ["title", "key-file"]
    ("mirror", "create") => ["url"]
    ("mirror", "verify-host") => ["fingerprint"]
    ("mr", "create") => ["title"]
    ("release", "upload") => ["file"]
    ("mr", "diff" | "merge" | "jump-queue" | "approve-checks") => ["version"]
    ("mr", "queue") => ["branch"]
    ("mr", "dequeue") => ["queue-entry"]
    ("mr", "comment") => ["version", "body-file"]
    ("mr", "review") => ["version", "decision"]
    ("mr", "request-review") => ["version", "reviewer"]
    ("mr" | "issue", "edit" | "close" | "reopen") | ("mr", "draft" | "ready") =>
      ["edit-version"]
    ("mr", "delete-comment" | "restore-comment") => ["comment", "version"]
    ("mr", "inline-comment") =>
      ["version", "path", "side", "start-line", "body-file"]
    ("mr", "reply") => ["discussion", "body-file"]
    ("mr", "resolve-discussion" | "reopen-discussion") =>
      ["discussion", "state-version"]
    ("issue", "create") => ["title"]
    ("issue", "comment") => ["body-file"]
    ("ci", "run") => ["branch", "workflow"]
    ("ci", "logs") => ["attempt"]
    ("attachment", "upload") => ["file"]
    ("webhook", "create" | "edit") => ["body-file"]
    ("webhook", "delivery" | "redeliver") => ["delivery"]
    ("webhook" | "secret" | "variable", "delete") => ["version"]
    ("secret", "set") => ["version", "branch", "workflow"]
    ("variable", "set") => ["version", "body-file"]
    _ => []
  }
}

///|
fn client_flags() -> Array[@argparse.FlagArg] {
  [
    @argparse.FlagArg(
      "allow-http",
      about="Allow HTTP only for a trusted local test server.",
      global=true,
    ),
    @argparse.FlagArg(
      "json",
      about="Print API JSON to stdout and structured errors to stderr.",
      global=true,
    ),
    @argparse.FlagArg(
      "draft",
      about="Create the merge request as a draft.",
      global=true,
      hidden=true,
    ),
  ]
}

///|
fn client_options(
  visible : Array[String],
  group~ : String = "",
) -> Array[@argparse.OptionArg] {
  command_option_names().map(name => {
    client_option(name, hidden=!visible.contains(name), group~)
  })
}

///|
fn client_commands() -> Array[@argparse.Command] {
  command_groups().map(entry => {
    let (group, actions) = entry
    if group == "api" {
      return @argparse.Command(
        "api",
        about="Call the configured MoonHub JSON REST API.",
        arg_required_else_help=true,
        positionals=[
          @argparse.PositionArg("method", about="GET, POST, PATCH or DELETE."),
          @argparse.PositionArg(
            "api-path",
            about="Path below /-/api/v1, starting with /, with an optional query.",
          ),
        ],
        flags=[],
        options=[
          @argparse.OptionArg(
            "input",
            about="UTF-8 file containing the JSON request body (up to 16 MiB).",
            conflicts_with=["field"],
          ),
          @argparse.OptionArg(
            "field",
            about="Set a string field in the JSON request body (KEY=VALUE, repeatable).",
            action=Append,
            conflicts_with=["input"],
          ),
        ],
      )
    }

    @argparse.Command(
      group,
      about=command_description(group, ""),
      arg_required_else_help=group != "inbox",
      subcommand_required=group != "inbox",
      options=if group == "inbox" {
        action_options(group, "list").map(name => client_option(name))
      } else {
        []
      },
      flags=[],
      subcommands=actions.map(action => {
        if group == "auth" && action == "token" {
          return @argparse.Command(
            "token",
            about=command_description(group, action),
            arg_required_else_help=true,
            subcommand_required=true,
            subcommands=[
              @argparse.Command(
                "create",
                about="Write a short-lived repository token to a new private file.",
                options=[
                  @argparse.OptionArg(
                    "name",
                    about="Token name for the account's token list.",
                    required=true,
                  ),
                  @argparse.OptionArg(
                    "permission",
                    about="read or write.",
                    required=true,
                  ),
                  @argparse.OptionArg(
                    "minutes",
                    about="Lifetime from 1 to 1440 minutes.",
                    required=true,
                  ),
                  @argparse.OptionArg(
                    "output",
                    about="New path to write the token; permissions are 0600.",
                    required=true,
                  ),
                ],
              ),
            ],
          )
        }
        let positional = match (group, action) {
          ("branch-protection", "set" | "remove") =>
            Some(("branch-name", "Exact Git branch name."))
          ("ssh-key", "delete") =>
            Some(("key-id", "SSH key ID from ssh-key list."))
          ("repo", "file") =>
            Some(("file-path", "Path to the file in the repository."))
          ("repo", "list") => None
          ("release", "create") =>
            Some(("tag", "Git tag for the new release draft."))
          ("release", _) =>
            Some(("number", "Release ID from release create --json."))
          ("repo", _) =>
            Some(
              (
                "repository", "Repository as OWNER/NAME; also accepted via --repo.",
              ),
            )
          ("secret" | "variable", "set" | "delete") =>
            Some(
              ("name", "Repository secret/variable name, for example REGION."),
            )
          ("mr" | "issue" | "ci", "list" | "create" | "run")
          | ("mr", "queue") => None
          ("mr" | "issue" | "ci", _) =>
            Some(
              (
                "number", "Resource number from list/view output (positive decimal).",
              ),
            )
          ("webhook" | "mirror", "list" | "create") => None
          ("mirror", _) =>
            Some(("number", "Mirror ID from mirror list --json."))
          ("webhook", _) =>
            Some(("number", "Webhook ID from webhook list --json."))
          ("inbox", "read") =>
            Some(("number", "Notification ID from inbox --json."))
          _ => None
        }
        @argparse.Command(
          action,
          about=command_description(group, action),
          options=action_options(group, action).map(name => {
            client_option(name, group~, action~)
          }),
          flags=if group == "mirror" && action == "edit" {
            [
              @argparse.FlagArg(
                "all-branches",
                about="Return to syncing all branches and tags.",
                conflicts_with=["branch"],
              ),
            ]
          } else if group == "ci" && action == "rerun" {
            [
              @argparse.FlagArg(
                "failed",
                about="Rerun failed jobs and their dependents, reusing successful prerequisites.",
              ),
            ]
          } else if group == "mr" && action == "checks" {
            [
              @argparse.FlagArg(
                "wait",
                about="Wait for the current MR version to become ready or blocked.",
              ),
            ]
          } else if group == "release" && action == "create" {
            [
              @argparse.FlagArg(
                "prerelease",
                about="Mark the draft as a prerelease.",
              ),
            ]
          } else if group == "mr" && action == "create" {
            [
              @argparse.FlagArg(
                "push",
                about="Push the current branch to the matching origin before creating the MR.",
              ),
              @argparse.FlagArg(
                "draft",
                about="Create as a draft; use mr ready to request review.",
                global=true,
              ),
            ]
          } else {
            []
          },
          positionals=match positional {
            Some((name, about)) =>
              [
                @argparse.PositionArg(
                  name,
                  about~,
                  num_args=if group == "repo" && action != "file" {
                    @argparse.ValueRange(lower=0, upper=1)
                  } else {
                    @argparse.ValueRange::single()
                  },
                ),
              ]
            None => []
          },
        )
      }),
    )
  })
}

///|
fn command() -> @argparse.Command {
  @argparse.Command(
    "moonhub",
    about="MoonHub CLI \{CLI_VERSION}: merge requests, issues and CI on your MoonHub server.\n\n" +
      setup_instructions("https://your-moonhub-server") +
      "\n\nStart with: moonx hackwaly/moonhub/cmd/moonhub@latest mr list --repo OWNER/NAME\n" +
      "Optional Bash/Zsh shortcut: alias moonhub='moonx hackwaly/moonhub/cmd/moonhub@latest'\n" +
      "Use moonhub help COMMAND or moonhub COMMAND ACTION --help for examples.\n" +
      "MR descriptions can use Closes #123 to close an issue after merge.\n" +
      "Exit codes: 0 success/help, 1 failed operation or wait, 2 invalid input or missing setup.\n" +
      "Automation: MOONHUB_SERVER, MOONHUB_TOKEN, MOONHUB_REPOSITORY; --json prints API JSON and structured errors.\n" +
      "Credentials: $XDG_CONFIG_HOME/moonhub/auth.json (default $HOME/.config/moonhub/auth.json).",
    version=CLI_VERSION,
    arg_required_else_help=true,
    subcommand_required=true,
    options=client_options(["server", "token-file", "repo"]),
    flags=client_flags(),
    subcommands=client_commands(),
  )
}
